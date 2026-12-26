import Foundation

private final class TestVault: PersonalKeyStore {
    var value: String?
    func read() throws -> String? { value }
    func replace(_ value: String) throws { self.value = value }
    func remove() throws { value = nil }
}
private final class Responses {
    var requests: [URLRequest] = []
    var status = 200
    var citation = 1
    var refuse = false
    var delay = false
    var badText = ""
    var limitedText = ""
    var texts: [String] = []
    var embeddingRequests: [URLRequest] = []
    var embeddingStatus = 200
    var embeddingDelay = false
    var embeddingFault = ""
    var axes: [String:Int] = [:]
    func vectorResponse(_ request: URLRequest) async throws -> (Data,Int) {
        embeddingRequests.append(request)
        if embeddingDelay { try await Task.sleep(for:.milliseconds(170)) }
        if embeddingFault == "timeout" { throw URLError(.timedOut) }
        let obj = try JSONSerialization.jsonObject(with:request.httpBody!) as! [String:Any]
        let passages = obj["input"] as! [String]
        var rows: [[String:Any]] = []
        for (i,passage) in passages.enumerated() {
            var vector=[Float](repeating:0,count:embeddingFault == "shape" ? 9 : 256)
            let axis = axes[passage] ?? (embeddingRequests.count % 180 + 10)
            if embeddingFault != "zero" { vector[axis % vector.count] = 2 }
            rows.append(["index":embeddingFault == "index" ? 7 : i,"embedding":vector])
        }
        let reply:[String:Any] = ["model":embeddingFault == "model" ? "wrong" : SemanticStamp.model,"data":Array(rows.reversed())]
        return (try JSONSerialization.data(withJSONObject:reply),embeddingStatus)
    }
    func handle(_ request: URLRequest) async throws -> (Data,Int) {
        if request.url?.path == "/v1/embeddings" { return try await vectorResponse(request) }
        self.requests.append(request)
        let obj = try JSONSerialization.jsonObject(with:request.httpBody!) as! [String:Any]
        let input = (obj["messages"] as! [[String:String]])[1]["content"]!
        self.texts.append(input)
        if delay { try await Task.sleep(for:.milliseconds(180)) }
        let result: [String:Any]
        if input.contains("\"passages\"") {
            result = ["body":"Example answer","change":"Added perspective","citations":[citation]]
        } else {
            result = ["title":"Seed journal","category":"Task","takeaway":"Test shade","topics":["Plant care","Gardens"],"action":"Check soil","due":"2027-01-15"]
        }
        let content = String(decoding:try JSONSerialization.data(withJSONObject:result),as:UTF8.self)
        let reply: [String:Any] = ["choices":[["finish_reason":(refuse || input == badText) ? "length" : "stop","message":["content":content]]]]
        return (try JSONSerialization.data(withJSONObject:reply),input == limitedText ? 429 : status)
    }
}
@main enum ThinkingTests {
    @MainActor static func main() async throws {
        var count = 0
        func check(_ ok: Bool, _ name: String) throws {
            guard ok else { throw LocalFailure("FAILED " + name) }
            count += 1
            print("PASS",name)
        }
        func waitFor(_ action: () -> Bool) async throws {
            for _ in 0..<300 {
                if action() { return }
                try await Task.sleep(for:.milliseconds(20))
            }
            throw LocalFailure("Timeout")
        }
        let root = URL(fileURLWithPath:ProcessInfo.processInfo.environment["JX_ACCEPT_CONTAINER"]!)
        let store = try LocalStore.open()
        try check(store.root.path.hasPrefix(root.path),"isolated store")
        let alt = root.appendingPathComponent("Libraries/another/Records")
        try FileManager.default.createDirectory(at:alt,withIntermediateDirectories:true)
        try Data("another".utf8).write(to:alt.appendingPathComponent(".library-scope"))
        try check(DeviceKey(libraryRoot:alt).account != DeviceKey(libraryRoot:store.root).account,"separate Keychain accounts")
        try check(DeviceKey(libraryRoot:store.root).account == DeviceKey(libraryRoot:root.appendingPathComponent("new-container/Records")).account,"standalone identity survives app update")
        var draft = PhoneDraft()
        draft.edit("Private unsaved draft")
        try draft.persist(in:store)
        let draftBytes = try Data(contentsOf:PhoneDraft.index(store))
        func add(_ text: String) throws -> NoteInput {
            var fresh = PhoneDraft()
            fresh.edit(text)
            let item = try QuickCapture.save(fresh,in:store).record
            let parts = try store.itemCommit(item).manifest
            let content = parts.filter { $0.kind == "text" }.compactMap(\.text).joined(separator:"\n")
            return NoteInput(id:item.id,date:Date(),title:"Title",text:content)
        }
        let a = try add("Lunar gardens need shade. #alone")
        let b = try add("Lunar gardens attract moths.")
        let c = try add("今天看了城市公园的规划。")
        let d = try add("分享城市公园的案例。")
        let baseline = try Data(contentsOf:store.root.appendingPathComponent(a.id+"/record.json"))
        let notes = [a,b,c,d]
        let local = ThoughtIndex(notes)
        try check(local.topics.contains { $0.id == "lunar gardens" && $0.members == [a.id,b.id] },"cross-note phrase")
        try check(local.topics.contains { $0.id == "城市公园" },"Chinese topic")
        try check(local.topics.contains { $0.id == "alone" && $0.members == [a.id] },"explicit hashtag")
        try check(ThoughtIndex([a]).topics.count == 1,"no spurious single-note grouping")
        try check(local.search("unrelated",in:Inquiry()).isEmpty,"no invented result")
        try check(local.search("城市公园",in:Inquiry()).count == 2,"search original Chinese wording")
        try check(local.search("anything",in:Inquiry(topic:"alone")).map(\.id) == [a.id],"topic fence")
        let vault = TestVault(), replies = Responses()
        let api = PersonalGPT(vault:vault,transport:replies.handle)
        let mind = ThinkingSession(root:store.root,api:api)
        mind.sync(notes)
        try await waitFor { mind.index.documents == notes }
        mind.captured(a.id)
        try check(!mind.configured && mind.state.pending.isEmpty && replies.requests.isEmpty,"no API without opt-in")
        let fake = "fixture-"+UUID().uuidString
        var invalidModel = false
        do { try mind.setKey(fake,model:"sk-"+fake) } catch { invalidModel = true }
        try check(invalidModel && vault.value == nil,"reject key pasted into model field")
        try mind.setKey(fake,model:"gpt-4.1-mini")
        mind.captured(b.id)
        try check(vault.value == fake && !mind.state.automatic && replies.requests.isEmpty,"settings do not submit records")
        try await mind.testConnection()
        try check(replies.texts.count == 1 && replies.texts[0].contains("reading project"),"test connection uses fiction")
        let sent = replies.requests[0]
        let body = try JSONSerialization.jsonObject(with:sent.httpBody!) as! [String:Any]
        try check(sent.url?.absoluteString == "https://api.openai.com/v1/chat/completions" && sent.httpMethod == "POST","fixed HTTPS origin")
        try check(sent.value(forHTTPHeaderField:"Authorization") == "Bearer "+fake && body["store"] as? Bool == false,"credential header and store false")
        try check((body["response_format"] as? [String:Any])?["type"] as? String == "json_schema","structured request")
        mind.automatic(true)
        mind.sync(notes)
        try check(replies.requests.count == 1 && mind.state.pending.isEmpty,"no old-library sweep")
        let e = try add("Lunar gardens require watering.")
        let current = [e]+notes
        mind.sync(current,deadlines:[e.id:Date().addingTimeInterval(0.3)])
        mind.captured(e.id)
        try await Task.sleep(for:.milliseconds(50))
        try check(replies.requests.count == 1 && mind.state.pending[e.id] != nil,"wait for undo")
        try await waitFor { mind.state.readings[e.id] != nil }
        try check(replies.texts == [replies.texts[0],e.text],"only new saved text sent")
        try check(mind.state.readings[e.id]?.thought.category == "Task","automatic category")
        try check(mind.state.readings[e.id]?.thought.proposedDate != nil && mind.state.readings[e.id]?.actionDate == nil,"proposal not confirmed")
        try await waitFor { mind.index.topics.contains { $0.id == "plant care" } }
        try check(mind.state.readings[e.id]?.thought.takeaway == "Test shade","takeaway")
        let undone = try add("This should never be sent.")
        mind.sync([undone]+current,deadlines:[undone.id:Date().addingTimeInterval(0.18)])
        mind.captured(undone.id)
        mind.sync(current)
        try await waitFor { mind.state.pending.isEmpty }
        try check(replies.texts.count == 2,"removed note dropped")
        mind.sync([undone]+current,deadlines:[undone.id:Date().addingTimeInterval(1)])
        mind.captured(undone.id)
        mind.automatic(false)
        try check(mind.state.pending.isEmpty,"disabling clears queue")
        mind.sync(current)
        mind.tag("Archive",note:b.id)
        mind.rule(local.topics.first { $0.id == "lunar gardens" }!) { $0.name = "Moonlight planting"; $0.pinned = true }
        try await waitFor { mind.visible.first?.name == "Moonlight planting" }
        try check(mind.visible.first?.members.count == 3,"topic grows, rename and pin")
        try check(mind.index.search("Moonlight planting",in:Inquiry()).count == 3,"renamed topic still searchable")
        let temporary = mind.visible.first!
        mind.rule(temporary) { $0.hidden = true }
        try await waitFor { !mind.visible.contains(where:{ $0.id == temporary.id }) }
        mind.rule(temporary) { $0.hidden = false }
        try await waitFor { mind.visible.first?.name == temporary.name }
        try check(mind.visible.first?.members.count == 3,"hide and restore topic")
        mind.ask("Make sense of this week",recent:true)
        try check(mind.current?.rounds.last?.sources.count == 5 && replies.requests.count == 2,"broad question uses recent records locally")
        mind.keep(mind.current!.rounds.last!)
        mind.deleteThread(mind.current!.id)
        try check(mind.state.threads.isEmpty && mind.current == nil,"delete chat and saved copies")
        mind.start("lunar gardens")
        mind.ask("What do the gardens need?")
        let first = mind.current!.rounds.last!
        try check(first.sources.count == 3 && replies.requests.count == 2,"local first turn")
        mind.keep(first)
        mind.ask("What evidence disagrees?")
        let follow = mind.current!.rounds.last!
        try check(follow.sources.count == 3 && mind.current?.rounds.count == 2,"contextual local follow-up")
        replies.citation = 2
        do { try await mind.refine(follow,selected:[a.id],includePrevious:false) } catch {}
        try check(mind.current!.rounds.last!.revision == nil,"out-of-range citation rejected")
        let sentInput = try JSONSerialization.jsonObject(with:Data(replies.texts.last!.utf8)) as! [String:Any]
        try check(sentInput["passages"] as? [String] == [a.text] && sentInput["previous"] as? String == "","unchecked sources and context excluded")
        replies.citation = 1
        try await mind.refine(follow,selected:[b.id],includePrevious:true)
        let revised = mind.current!.rounds.last!
        try check(revised.cited.map(\.id) == [b.id] && revised.revision?.body == "Example answer","references mapped to selected note")
        try check(replies.texts.last!.contains(first.question),"optional previous exchange included")
        mind.keep(revised)
        try await mind.refine(mind.current!.rounds.last!,selected:[a.id],includePrevious:false)
        try check(mind.current!.rounds.filter(\.saved).count == 2 && mind.current!.rounds.count == 3,"saved versions retained")
        replies.status = 401
        await mind.analyze(a)
        try check(mind.errors[a.id]?.contains("API key") == true && mind.state.readings[a.id] == nil,"auth failure safe")
        replies.status = 429
        await mind.analyze(a)
        try check(mind.errors[a.id]?.contains("limit") == true,"quota error")
        replies.status = 200; replies.refuse = true
        await mind.analyze(a)
        try check(mind.state.readings[a.id] == nil,"partial response rejected")
        replies.refuse = false
        await mind.analyze(a)
        try check(mind.state.readings[a.id] != nil && mind.errors[a.id] == nil,"explicit retry")
        let reopened = try ThoughtState.read(store.root)
        try check(reopened.threads.first?.rounds.count == 3 && reopened.rules["lunar gardens"]?.pinned == true,"reopen history and topic rules")
        try check(try ThoughtState.read(root).threads.isEmpty,"a different library has no history")
        try check(try !String(contentsOf:ThoughtState.url(store.root),encoding:.utf8).contains(fake),"no secret in state")
        try check(try store.records().count == 6,"hidden analysis excluded from originals")
        try check(try Data(contentsOf:PhoneDraft.index(store)) == draftBytes,"draft remains byte-identical")
        try check(try Data(contentsOf:store.root.appendingPathComponent(a.id+"/record.json")) == baseline,"original remains byte-identical")
        let detached = ThinkingSession(root:alt,api:PersonalGPT(vault:TestVault(),transport:replies.handle))
        try check(!detached.configured && detached.state.threads.isEmpty && !detached.state.automatic,"no cross-library auto consent")
        let priorCount = replies.texts.count
        mind.ask("Any later observations?",adding:c)
        try check(mind.current?.rounds.last?.sources.first?.id == c.id && replies.texts.count == priorCount,"explicit evidence addition stays local")
        try mind.forget()
        try check(vault.value == nil && !mind.configured && !mind.state.automatic,"key removal")
        print("NATIVE_THINKING_OK",count)

        count = 0
        let start = replies.texts.count
        let oldState = try Data(contentsOf:ThoughtState.url(store.root))
        let oldJSON = try JSONSerialization.jsonObject(with:oldState) as! [String:Any]
        try check(oldJSON["batch"] == nil && reopened.threads.count > 0,"pre-batch 4.1 state is readable")
        try check(!mind.beginBatch([b],keep:true) && replies.texts.count == start,"no key cannot submit")
        try mind.setKey(fake,model:"gpt-4.1-mini")
        let l = try add("A new long clipping " + String(repeating:"花",count:12430))
        let skip = try add("暂时不要分析这份私人资料")
        let blank = NoteInput(id:UUID().uuidString,date:nil,title:"Audio",text:" \n  ")
        let url = NoteInput(id:UUID().uuidString,date:nil,title:"Bookmark",text:"https://example.org/")
        let pool = [b,c,d,l,skip,blank,url,a,e]
        mind.sync(pool,deadlines:[skip.id:Date().addingTimeInterval(10)])
        try check(!mind.eligibleForBatch(blank) && !mind.eligibleForBatch(url),"no bare links or blank records")
        try check(!mind.eligibleForBatch(skip),"undo window protects newly captured text")
        try check(!mind.eligibleForBatch(a) && mind.eligibleForBatch(b),"already analyzed excluded")
        mind.update { $0.pending[c.id] = c.fingerprint }
        try check(!mind.eligibleForBatch(c),"new-note queue takes precedence")
        mind.update { $0.pending.removeValue(forKey:c.id); $0.readings[a.id]?.kept = true; $0.readings[a.id]?.done = true }
        try check(mind.beginBatch([b,l,b,blank,url,a],keep:true),"explicit approved subset")
        try check(!mind.beginBatch([c],keep:true),"second tap cannot start another run")
        try await waitFor { !mind.runningBatch }
        try check(Array(replies.texts.dropFirst(start)) == [b.text,l.excerpt] && l.excerpt.count == 12000,"exact, deduplicated, truncated selected text")
        try check(mind.state.readings[b.id]?.kept == true && mind.state.readings[l.id]?.thought.category == "Task","category and Knowledge")
        try check(mind.state.readings[a.id]?.done == true && mind.state.readings[a.id]?.kept == true,"prior decisions preserved")
        try check(mind.state.threads.count == reopened.threads.count && mind.state.tags[b.id] == ["Archive"],"history and manual tags preserved")
        let afterFirst = try ThoughtState.read(store.root)
        try check(afterFirst.batch?.successes == 2 && afterFirst.batch?.remaining == 0 && !afterFirst.automatic,"progress durable, opt-in unchanged")
        mind.clearBatch()
        try check(!mind.beginBatch([a,b,l],keep:true) && replies.texts.count == start + 2,"no repeat billing")
        mind.sync(pool)
        replies.status = 429
        try check(mind.beginBatch([c,d,skip],keep:false),"quota fixture start")
        try await waitFor { !mind.runningBatch }
        try check(replies.texts.count == start + 3 && mind.state.batch?.failed == 1 && mind.state.batch?.remaining == 2,"rate limits pause remaining notes")
        let restart = ThinkingSession(root:store.root,api:api)
        restart.sync(pool)
        restart.resume()
        try await Task.sleep(for:.milliseconds(35))
        try check(replies.texts.count == start + 3 && !restart.runningBatch,"relaunch never submits history")
        replies.status = 200
        restart.continueBatch(retryFailures:true)
        try await waitFor { !restart.runningBatch }
        try check(replies.texts.last == c.text && replies.texts.count == start + 4 && restart.state.batch?.remaining == 2,"retry sends failed only")
        try check(restart.state.readings[c.id]?.kept == false,"optional Knowledge switch off")
        let changed = NoteInput(id:skip.id,date:skip.date,title:skip.title,text:"unexpected replacement")
        restart.sync(pool.map { $0.id == skip.id ? changed : $0 })
        restart.continueBatch()
        try await waitFor { !restart.runningBatch }
        try check(replies.texts.last == d.text && !replies.texts.contains(changed.text) && restart.state.batch?.count(.skipped) == 1,"changed note not sent on resume")
        restart.clearBatch()
        let firstPause = try add("First selected text")
        let secondPause = try add("Second selected text")
        let thirdPause = try add("Third selected text")
        let chosen = [firstPause,secondPause,thirdPause]
        restart.sync(chosen)
        replies.delay = true
        let beforePause = replies.texts.count
        try check(restart.beginBatch(chosen,keep:true),"pause fixture")
        try await waitFor { !restart.jobs.isEmpty }
        restart.pauseBatch()
        try await waitFor { !restart.runningBatch }
        try check(restart.state.batch?.successes == 1 && replies.texts.count == beforePause + 1,"pause completes only in-flight note")
        restart.continueBatch()
        try await waitFor { !restart.jobs.isEmpty }
        restart.suspend()
        try await waitFor { restart.jobs.isEmpty }
        try check(!restart.runningBatch && restart.state.batch?.failed == 1 && restart.state.batch?.remaining == 1,"suspension marks uncertain request and stops")
        replies.delay = false
        restart.resume()
        try restart.setKey("",model:"test-alternate")
        restart.continueBatch()
        try check(!restart.runningBatch && restart.batchNotice.contains("model"),"model change needs review")
        try restart.setKey("",model:"gpt-4.1-mini")
        restart.continueBatch()
        try await waitFor { !restart.runningBatch }
        try check(restart.state.readings[thirdPause.id] != nil && restart.state.readings[secondPause.id] == nil,"resume skips interrupted requests")
        restart.clearBatch()
        let quality = try add("Invalid reply example")
        restart.sync([quality,secondPause])
        replies.badText = quality.text
        try check(restart.beginBatch([quality,secondPause],keep:true),"per-item failure fixture")
        try await waitFor { !restart.runningBatch }
        try check(restart.state.batch?.failed == 1 && restart.state.batch?.successes == 1 && restart.state.readings[quality.id] == nil,"malformed reply isolated")
        restart.clearBatch()
        var interrupted = HistoryBatch(model:restart.state.model,keep:true,entries:[HistoryBatch.Entry(quality)])
        interrupted.entries[0].status = .sending
        restart.update { $0.batch = interrupted }
        let reopenedBatch = ThinkingSession(root:store.root,api:api)
        try check(reopenedBatch.state.batch?.failed == 1 && !reopenedBatch.runningBatch,"uncertain request not replayed after crash")
        try check(try Data(contentsOf:PhoneDraft.index(store)) == draftBytes && Data(contentsOf:store.root.appendingPathComponent(a.id+"/record.json")) == baseline,"original and draft unchanged by batch")
        try check(try !String(contentsOf:ThoughtState.url(store.root),encoding:.utf8).contains(fake),"batch metadata contains no key")
        print("NATIVE_BATCH_OK",count)
        count = 0
        let untouched = try Data(contentsOf:ThoughtState.url(store.root))
        let unusedVault = TestVault()
        let networkOnly = PersonalGPT(vault:unusedVault,transport: { req in
            guard req.httpMethod == "GET", req.url?.absoluteString == "https://api.openai.com/v1/models",
                  req.value(forHTTPHeaderField:"Authorization") == nil, req.httpBody == nil else {
                throw LocalFailure("Unexpected material on reachability test")
            }
            return (Data(),401)
        })
        try await networkOnly.checkNetwork()
        try check(unusedVault.value == nil, "network probe works without key, body or auth")
        for code in [303,403,407,500,200] {
            let probe = PersonalGPT(vault:vault,transport:{ _ in (Data(),code) })
            var safe = false
            do { try await probe.checkNetwork() } catch {
                safe = !error.localizedDescription.contains(fake)
            }
            try check(safe,"no false positive network check HTTP \(code)")
        }
        let replacement = "test-" + UUID().uuidString
        let beforeVault = vault.value
        let oldModel = restart.state.model
        try await restart.testConnection(key:replacement,model:"replacement-model")
        let testRequest = replies.requests.last!
        let testBody = try JSONSerialization.jsonObject(with:testRequest.httpBody!) as! [String:Any]
        try check(testRequest.value(forHTTPHeaderField:"Authorization") == "Bearer "+replacement && testBody["model"] as? String == "replacement-model","test uses unsaved key and model")
        try check(vault.value == beforeVault && restart.state.model == oldModel,"test never commits values")
        try check(replies.texts.last == "My reading project starts with a short story.","no real text in model test")
        let priorTests = replies.requests.count
        do { try await restart.testConnection(key:"short",model:oldModel) } catch {}
        try check(replies.requests.count == priorTests,"bad input stays local")
        let faults: [(URLError.Code,String)] = [
            (.notConnectedToInternet,"internet"),(.cannotFindHost,"DNS"),(.dnsLookupFailed,"DNS"),
            (.cannotConnectToHost,"connect"),(.networkConnectionLost,"lost"),(.timedOut,"timed out"),
            (.secureConnectionFailed,"Secure"),(.serverCertificateUntrusted,"Secure"),(.cancelled,"canceled")]
        for (code,hint) in faults {
            let network = PersonalGPT(vault:vault,transport:{ _ in
                throw NSError(domain:NSURLErrorDomain,code:code.rawValue,userInfo:[NSLocalizedDescriptionKey:replacement])
            })
            var message = ""
            do { _ = try await network.analyze(text:"Demo",date:nil,model:oldModel) }
            catch { message = error.localizedDescription }
            try check(message.contains(hint) && message.contains(String(code.rawValue)) && !message.contains(replacement),"safe specific URL error \(code.rawValue)")
        }
        for code in [400,401,403,404,407,429,503] {
            let service = PersonalGPT(vault:vault,transport:{ _ in (Data(replacement.utf8),code) })
            var message = ""
            do { _ = try await service.analyze(text:"Demo",date:nil,model:oldModel) }
            catch { message = error.localizedDescription }
            try check(message.contains(String(code)) && !message.contains(replacement),"redacted HTTP \(code)")
        }
        for (reason,hint) in [("credit_balance_exhausted","No API credits left"),("insufficient_quota","Insufficient API quota"),
                              ("rate_limit_exceeded","Too many requests"),("slow_down","Too many requests"),
                              ("organization_spend_limit_exceeded","Organization spending limit"),
                              ("project_spend_limit_exceeded","Project spending limit"),
                              ("api_key_spend_limit_exceeded","API key spending limit"),(replacement,"rate or usage limit")] {
            let payload = try JSONSerialization.data(withJSONObject:["error":["code":reason,"message":replacement]])
            let service = PersonalGPT(vault:vault,transport:{ _ in (payload,429) })
            var paused = false
            do { _ = try await service.analyze(text:"Demo",date:nil,model:oldModel) }
            catch let e as ThinkingError {
                paused = e.pauseBatch && e.localizedDescription.contains(hint) && e.localizedDescription.contains("429")
                    && !e.localizedDescription.contains(replacement) && !e.localizedDescription.contains("fewer notes")
            }
            try check(paused,"safe limit hint: " + hint)
        }
        for (code,hint) in [(429,"rate limited"),(503,"service returned an error")] {
            let service = PersonalGPT(vault:unusedVault,transport:{ _ in (Data(replacement.utf8),code) })
            var safe = false
            do { try await service.checkNetwork() } catch {
                let msg = error.localizedDescription
                safe = msg.contains(hint) && msg.contains("No key was sent") && !msg.contains(replacement)
            }
            try check(safe,"anonymous probe HTTP \(code)")
        }
        let timeout = PersonalGPT(vault:unusedVault,transport:{ _ in throw URLError(.timedOut) })
        var probeOnly = false
        do { try await timeout.checkNetwork() } catch {
            probeOnly = error.localizedDescription.contains("network check timed out") && !error.localizedDescription.contains("note")
        }
        try check(probeOnly,"network timeout avoids note advice")
        try check(try Data(contentsOf:ThoughtState.url(store.root)) == untouched,"diagnostics have no write side effects")
        print("DIAGNOSTICS_OK",count)
        count = 0
        let reviewed = ThinkingSession(root:store.root,api:api)
        reviewed.clearBatch()
        replies.badText = ""
        let originalSet = try (1...35).map { try add("Field observations \($0) about planting and shade.") }
        reviewed.sync(originalSet)
        let withheld = Set(originalSet.suffix(3).map(\.id))
        let beforeReview = replies.texts.count
        reviewed.exclude(withheld,fromBatch:true)
        let restored = ThinkingSession(root:store.root,api:api)
        restored.sync(originalSet)
        try check(restored.state.excludedFromBatch == withheld && replies.texts.count == beforeReview,"cancel and reopen preserves 3 exclusions with zero requests")
        try check(restored.beginBatch(originalSet,keep:true) && restored.state.batch?.entries.count == 32,"35 notes minus 3 excluded")
        restored.pauseBatch()
        try await waitFor { !restored.runningBatch }
        try check(restored.state.batch?.remaining == 32,"pause before dispatch")
        restored.clearBatch()
        restored.exclude(withheld,fromBatch:false)
        replies.limitedText = originalSet[14].text
        try check(restored.beginBatch(originalSet,keep:true),"explicitly reselect 35")
        try await waitFor { !restored.runningBatch }
        let paused = restored.state.batch!
        try check(paused.successes == 14 && paused.remaining == 20 && paused.failed == 1,"429 on 15th keeps 14 successes, 20 waiting and one failed")
        try check(paused.statusTitle.contains("429") && paused.pauseReason?.contains("429") == true,"specific paused reason persisted")
        let fresh = ThinkingSession(root:store.root,api:api)
        fresh.sync(originalSet)
        try check(fresh.batchNotice.contains("429") && replies.texts.count == beforeReview + 15,"reopening preserves reason and does not auto-retry")
        replies.limitedText = ""
        fresh.continueBatch()
        try await waitFor { !fresh.runningBatch }
        try check(fresh.state.batch?.successes == 34 && fresh.state.batch?.failed == 1,"resume ignores failed and completed")
        fresh.continueBatch(retryFailures:true)
        try await waitFor { !fresh.runningBatch }
        try check(fresh.state.batch?.successes == 35 && replies.texts.count == beforeReview+36 && replies.texts.last == originalSet[14].text,"retry just failed note")
        try check(originalSet.allSatisfy { fresh.state.readings[$0.id]?.kept == true },"all 35 takeaways in Knowledge")
        fresh.clearBatch()
        let privateDoc = try add("Private note. Do not send.")
        let oldTopic = try add("Private journal #TopicA")
        let external = try add("Field report #TopicB")
        fresh.sync([privateDoc,oldTopic,external])
        fresh.exclude([privateDoc.id],fromBatch:true)
        try check(fresh.beginBatch([privateDoc,oldTopic],keep:true),"second selection with exclusions")
        try await waitFor { !fresh.runningBatch && fresh.index.topics.contains(where:{ $0.id == "topica" }) }
        try check(!replies.texts.contains(privateDoc.text),"private text stays local through confirm")
        fresh.clearBatch()
        let beforeAttach = replies.texts.count
        fresh.start("topica")
        fresh.ask("What is recorded here?")
        fresh.includeEvidence(external)
        try check(fresh.state.tags[external.id] == nil && fresh.index.topics.first(where:{ $0.id == "topica" })?.members == [oldTopic.id],"cross-topic evidence never silently retagged")
        fresh.ask("What evidence disagrees?")
        try check(fresh.current?.rounds.last?.sources.contains(where:{ $0.id == external.id }) == true,"supplement stays available to follow-up")
        fresh.includeEvidence(external,alsoTag:true)
        try check(fresh.state.tags[external.id] == ["topica"],"explicit tagging works")
        fresh.searchAllNotes()
        try check(fresh.askScope == nil && fresh.current?.topic == nil && replies.texts.count == beforeAttach,"search all leaves history intact and does not send")
        let toPause = try add("Another new note")
        fresh.sync([toPause])
        try check(fresh.beginBatch([toPause],keep:false),"pause on leaving")
        fresh.pauseBatch(background:true)
        try await waitFor { !fresh.runningBatch }
        try check(fresh.state.batch?.pauseReason?.contains("left Jianxiang") == true && !replies.texts.contains(toPause.text),"background pause explained")
        var prompts = Inquiry()
        try check(prompts.suggestions.count == 2,"suggestions available in a new conversation")
        prompts.rounds.append(Round(question:"What could I try next?",sources:[]))
        try check(prompts.suggestions == ["What evidence disagrees?"],"hide a repeated follow-up prompt")
        prompts.rounds.append(Round(question:"what evidence disagrees?",sources:[]))
        try check(prompts.suggestions.isEmpty,"do not cycle between suggestions")
        print("UX_REVIEW_OK",count)
        count=0
        let day=Date(timeIntervalSince1970:1_770_000_000)
        func sample(_ id:String,_ text:String,_ days:Int=0) -> NoteInput {
            NoteInput(id:id,date:day.addingTimeInterval(86400*Double(days)),title:"Generated common title",text:text)
        }
        let later=sample("late","把导入变成可跳过，首次保存人数增加。",7)
        let earlier=sample("old","新用户在导入页放弃。")
        let another=sample("third","导入后的空白页面让人困惑。",-2)
        let absent=sample("other","Buy paper for the printer.",-3)
        let samples=[later,earlier,another,absent]
        let proof=ThoughtIndex(samples).latestConnection!
        try check(proof.term=="导入" && proof.earlier.passage==earlier.text && proof.later.passage==later.text,"two literal Chinese sentences in date order")
        try check(proof.pair.allSatisfy{$0.passage.contains(proof.term)},"visible word in both quotes")
        try check(ThoughtIndex([earlier]).latestConnection==nil,"no pair for one original")
        try check(ThoughtIndex([earlier,sample("clone",earlier.text,2)]).latestConnection==nil,"no copy matched against itself")
        try check(ThoughtIndex([earlier,sample("clone2","  新用户在导入页放弃！",3)]).latestConnection==nil,"punctuation and whitespace duplicates")
        try check(ThoughtIndex([earlier,absent]).latestConnection==nil,"generated titles are not a reason to match")
        try check(ThoughtIndex([sample("u1","https://example.com/products/a"),sample("u2","https://example.com/products/b",1)]).latestConnection==nil,"URLs excluded")
        try check(ThoughtIndex([sample("s1","Project update today",1),sample("s2","Project update tomorrow")]).latestConnection==nil,"no generic update pairing")
        try check(ThoughtIndex([later,earlier],state:ThoughtState(rules:["导入":TopicRule(hidden:true)])).latestConnection==nil,"hidden keyword")
        let en1=sample("en-1","People leave during import setup.")
        let en2=sample("en-2","Making IMPORT optional gets more people to their first note.",5)
        let english=ThoughtIndex([en2,en1]).latestConnection
        try check(english?.term=="import" && english?.later.passage.contains("IMPORT")==true,"case-insensitive match preserves original case")
        try check(ThoughtIndex([sample("tag","Plan A #AI"),sample("tag2","Plan B #AI",2)]).latestConnection?.term=="ai","explicit short tag")
        let long=sample("long",String(repeating:"a",count:500)+"。我们重新设计导入入口。",8)
        try check(ThoughtIndex([long,earlier]).latestConnection?.later.passage=="我们重新设计导入入口。","quote near actual match in long original")
        let demo=store.root.appendingPathComponent("comparison-tests")
        try FileManager.default.createDirectory(at:demo,withIntermediateDirectories:true)
        let localPair=ThinkingSession(root:demo,api:api)
        let requestsBefore=replies.requests.count
        localPair.sync(samples)
        try await waitFor {localPair.index.latestConnection != nil}
        try check(localPair.compare(proof) && localPair.tab == .ask,"single action opens a comparison")
        try check(localPair.current?.rounds.first?.sources==proof.pair && replies.requests.count==requestsBefore,"no unselected passages or automatic requests")
        try check(localPair.compare(proof) && localPair.state.threads.count==1,"repeated compare reopens the thread")
        localPair.ask("What could I try next?")
        try check(Set(localPair.current!.rounds.last!.sources.map(\.id))==["old","late"],"follow-ups stay with the pair")
        localPair.searchBeyondComparison()
        try check(localPair.current!.rounds.last!.sources.first?.id=="third" && localPair.current!.rounds.last!.sources.count==3,"deliberate search finds one new passage")
        localPair.searchBeyondComparison()
        try check(!localPair.comparisonNotice.isEmpty && localPair.current!.rounds.count==3,"no new material never duplicates a round")
        localPair.keep(localPair.current!.rounds.last!)
        let copy=try ThoughtState.read(demo)
        try check(copy.threads.first?.rounds.last?.saved==true && copy.threads.first?.comparisonTerm=="导入","save and reopen comparison")
        localPair.hideConnection(proof,hidden:true)
        try await waitFor {localPair.index.latestConnection?.earlier.id != earlier.id}
        try check(try ThoughtState.read(demo).hiddenComparisons?.contains(proof.key)==true,"hide specific pair durably")
        localPair.hideConnection(proof,hidden:false)
        try await waitFor {localPair.index.latestConnection?.earlier.id==earlier.id}
        try check(localPair.index.latestConnection==proof,"undo restores the same pair")
        localPair.sync([later,another])
        try check(!localPair.compare(proof),"removed source cannot be compared")
        try check(replies.requests.count==requestsBefore,"all local comparison actions are free of model requests")
        let pairBatch=HistoryBatch(model:oldModel,keep:true,entries:samples.map(HistoryBatch.Entry.init))
        var recorded=ThoughtState(batch:pairBatch)
        let fixtureThought=Thought(title:"Demo",category:"Idea",takeaway:"Example only",topics:["demo"],action:"",due:"")
        for note in samples { recorded.readings[note.id]=Reading(fingerprint:note.fingerprint,thought:fixtureThought) }
        recorded.batch!.entries[0].status = .done
        recorded.batch!.entries[1].status = .failed
        try check(ThoughtIndex(samples,state:recorded).batchConnection==nil,"failures and waiting notes never appear in the batch comparison")
        recorded.batch!.entries[1].status = .done
        let partial=ThoughtIndex(samples,state:recorded).batchConnection
        try check(partial==proof,"completed pair already visible while paused")
        recorded.batch!.entries[2].status = .done
        try check(ThoughtIndex(samples,state:recorded).batchConnection==partial,"resume preserves the displayed pair")
        recorded.excludedFromBatch=["old","third"]
        try check(ThoughtIndex(samples,state:recorded).batchConnection==nil,"batch exclusions preserved")
        recorded.excludedFromBatch=nil
        recorded.readings["late"]=Reading(fingerprint:"changed",thought:fixtureThought)
        try check(ThoughtIndex(samples,state:recorded).batchConnection?.later.id != "late","ignore out-of-date analysis")
        let legacyV411=try JSONDecoder().decode(ThoughtState.self,from:Data(#"{"readings":{},"tags":{},"rules":{},"threads":[],"automatic":false,"pending":{},"model":"demo"}"#.utf8))
        try check(legacyV411.hiddenComparisons==nil,"legacy state remains readable")
        try check(NoteConnection.quote(sample("i","This is important."),"import")==nil,"do not treat a word fragment as new evidence")
        try check(NoteConnection.quote(sample("u","See https://example.com/import/now"),"import")==nil,"URL path is not a new source")
        try check(NoteConnection.quote(sample("m","Something important. We support import today."),"import")?.passage=="We support import today.","first whole word wins")
        let onsite=[sample("s4","We made import optional and more people saved a first note.",9),sample("s3","New users leave when we ask them to import a file.",2),sample("s2","Three readers asked to import a sample file first.",-5)]
        try check(ThoughtIndex(onsite).latestConnection?.term=="import","simulator fixture matches without title metadata")
        let work = (0..<200).map { i in sample("case-\(i)",i < 80 ? "Customer \(i)" : "Item \(i)",200-i) }
        try check(ThoughtIndex(work).latestConnection==nil,"common customer in 80 of 200 notes is not a connection")
        let tagged = (0..<200).map { i in sample("tag-\(i)",i < 80 ? "#Customer \(i)" : "Item \(i)",200-i) }
        try check(ThoughtIndex(tagged).latestConnection==nil,"common hashtags cannot force a connection")
        try check(ThoughtIndex(tagged).topics.contains(where:{ $0.id=="customer" && $0.members.count==80 }),"high frequency topic remains in the library")
        let specific=[sample("a1","Customer 75 asked about onboarding.",204),sample("a2","Customer 29 finished onboarding.",201)] + work
        try check(ThoughtIndex(specific).latestConnection?.term=="onboarding","rare words still connect within a noisy library")
        let pricing=sample("p","最终定价还需要讨论。",1)
        let falsePrice=sample("fp","决定价格前先调研。",-2)
        let falseImport=sample("fi","引导入门最好用示例。",-3)
        try check(ThoughtIndex([pricing,falsePrice]).latestConnection==nil,"决定价格 is not 定价")
        try check(ThoughtIndex([later,falseImport]).latestConnection==nil,"引导入门 is not 导入")
        try check(NoteConnection.quote(falsePrice,"定价")==nil,"expanded search respects pricing word boundaries")
        try check(NoteConnection.quote(falseImport,"导入")==nil,"expanded search respects import word boundaries")
        try check(NoteConnection.quote(sample("multiple","引导入门不够。可以导入文件。"),"导入")?.passage=="可以导入文件。","skip cross-word hit for real Chinese match")
        try check(NoteConnection.quote(pricing,"定价") != nil,"pricing term remains usable")
        let mixed="Important details include import results."
        try check(NoteConnection.termRange("import",in:mixed)?.lowerBound==mixed.range(of:"import",options:.backwards)?.lowerBound,"only whole term highlighted in same sentence")
        localPair.sync([later,earlier,falseImport])
        try await waitFor { localPair.index.documents.count==3 }
        try check(localPair.compare(proof),"reopen comparison with a confusing near-match")
        localPair.searchBeyondComparison()
        try check(localPair.current?.rounds.count==1 && !localPair.comparisonNotice.isEmpty,"no cross-word evidence added by a real follow-up")
        try check(replies.requests.count==requestsBefore,"negative searches also stay local")
        let fillers=ThoughtIndex([sample("fill1","The new guide for visitors and guests."),sample("fill2","The new recipe for tea and toast.",1)])
        try check(fillers.topics.isEmpty,"do not grow topics from English filler words")
        try check(ThoughtIndex([sample("tagged","One explicit #new tag.")]).topics.contains(where:{ $0.id=="new" }),"explicit user tags still win over filler words")
        print("COMPARISON_OK",count)
        try await semanticTests(root)
    }
    @MainActor static func semanticTests(_ root:URL) async throws {
        let dir=root.appendingPathComponent("meaning-fixture")
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        var count=0
        func verify(_ ok:Bool,_ name:String) throws {
            guard ok else { throw LocalFailure("FAILED semantic: "+name) }
            count += 1
            print("PASS",name)
        }
        func wait(_ action:()->Bool) async throws {
            for _ in 0..<400 {
                if action() { return }
                try await Task.sleep(for:.milliseconds(20))
            }
            throw LocalFailure("Timed out in semantic checks after \(count)")
        }
        func note(_ text:String,_ days:Int) throws -> NoteInput {
            let id=UUID().uuidString.lowercased()
            let folder=dir.appendingPathComponent(id)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            try Data("{}".utf8).write(to:folder.appendingPathComponent("record.json"))
            return NoteInput(id:id,date:Date(timeIntervalSince1970:1_760_000_000 + Double(days*86400)),title:"Title never sent",text:text)
        }
        let first=try note("很多人在注册时放弃了。",1)
        let next=try note("Letting visitors skip sign-up led to more first purchases.",6)
        let other=try note("Guest checkout removes a barrier for new buyers.",-2)
        let unrelated=try note("A garden needs shade in the afternoon.",0)
        let docs=[next,first,unrelated,other]
        let vault=TestVault(), transport=Responses()
        let api=PersonalGPT(vault:vault,transport:transport.handle)
        let mind=ThinkingSession(root:dir,api:api)
        transport.axes=[first.text:1,next.text:1,other.text:1,unrelated.text:2]
        var total:Int { transport.requests.count + transport.embeddingRequests.count }
        let key="fixture-"+UUID().uuidString
        mind.sync(docs)
        try await wait {mind.index.documents==docs}
        try verify(mind.index.latestConnection == nil,"zero keyword overlap in multilingual fixture")
        await mind.analyze(first)
        try verify(total==0 && !mind.meaningEnabled,"no key uses words and never sends")
        try mind.setKey(key,model:"gpt-4.1-mini")
        try verify(total==0 && mind.meaningEnabled,"saving a key enables approved connections without scanning history")
        try await mind.testConnection(key:"test-"+key,checkMeaning:true)
        try verify(total==2 && transport.embeddingRequests[0].value(forHTTPHeaderField:"Authorization")=="Bearer test-"+key,"diagnostics use preview key for both models")
        try verify(vault.value==key && mind.state.readings.isEmpty,"testing never saves key or sample")
        transport.embeddingStatus=403
        do { try await mind.testConnection(checkMeaning:true); throw LocalFailure("permission failure ignored") }
        catch let e as ThinkingError { try verify(e.localizedDescription.contains("GPT passed") && e.localizedDescription.contains("403"),"separate permission errors") }
        transport.embeddingStatus=200
        let before=total
        await mind.analyze(first)
        await mind.analyze(next)
        try await wait { mind.index.latestConnection?.semantic==true }
        guard let match=mind.index.latestConnection else { throw LocalFailure("no match") }
        try verify(total==before+4,"one analysis and one embedding request per approved note")
        let req=transport.embeddingRequests.last!
        let body=try JSONSerialization.jsonObject(with:req.httpBody!) as! [String:Any]
        try verify(req.url?.absoluteString=="https://api.openai.com/v1/embeddings" && req.httpMethod=="POST","fixed embeddings origin")
        try verify(Set(body.keys)==["input","model","dimensions","encoding_format"] && (body["input"] as? [String])==[next.text],"no titles, dates, older notes or chat sent for embedding")
        try verify(body["dimensions"] as? Int==256 && body["model"] as? String=="text-embedding-3-small" && body["encoding_format"] as? String=="float","pinned vector space and float format")
        try verify(match.pair.map(\.passage)==[first.text,next.text] && match.term.isEmpty,"verbatim quotes across different languages without fabricated term")
        try verify(match.valid(in:docs) && !match.question.contains("“”"),"semantic question makes no keyword claim")
        let prior=total
        await mind.analyze(first)
        mind.sync(docs)
        try verify(total==prior,"repeated analysis and refresh reuse stored vectors")
        try verify(mind.compare(match) && mind.current?.comparisonByMeaning==true,"Ask keeps match provenance")
        mind.ask("What should I test?")
        try verify(Set(mind.current!.rounds.last!.sources.map(\.id)) == [first.id,next.id],"comparison stays within selected originals")
        mind.searchBeyondComparison()
        try verify(mind.current?.rounds.count==2 && !mind.comparisonNotice.isEmpty && total==prior,"no implicit broader request")
        await mind.analyze(unrelated)
        await mind.analyze(other)
        try await wait { mind.index.meanings.count==4 }
        let after=total
        mind.searchBeyondComparison()
        try verify(mind.current?.rounds.last?.sources.first?.id==other.id && mind.current?.rounds.last?.sources.count==3,"expand returns only unseen relevant passage")
        mind.searchBeyondComparison()
        try verify(total==after && mind.current?.rounds.count==3,"repeat expansion uses cache only")
        let again=ThinkingSession(root:dir,api:api)
        again.sync(docs)
        try await wait { again.index.latestConnection?.semantic==true }
        try verify(total==after && again.index.latestConnection==match,"relaunch reconstructs vectors from private state")
        let persisted=try Data(contentsOf:ThoughtState.url(dir))
        try verify(!String(decoding:persisted,as:UTF8.self).contains(key),"credentials excluded from state")
        try verify(ThoughtIndex(docs,useMeaning:true).meanings.count==0,"no cross-library vector lookup")
        var cache=mind.state
        cache.excludedFromBatch=[first.id,other.id]
        try verify(ThoughtIndex(docs,state:cache,useMeaning:true).latestConnection==nil,"excluded and low similarity notes cannot force a pair")
        cache.excludedFromBatch=[other.id]
        cache.hiddenComparisons=[match.key]
        try verify(ThoughtIndex(docs,state:cache,useMeaning:true).latestConnection==nil,"hidden pair suppressed even across languages")
        cache.hiddenComparisons=nil
        let changed=NoteInput(id:next.id,date:next.date,title:next.title,text:"A completely different text.")
        try verify(ThoughtIndex([changed,first],state:cache,useMeaning:true).latestConnection==nil,"edited text invalidates cached vectors")
        try verify(ThoughtIndex([next,unrelated],state:cache,useMeaning:true).latestConnection==nil,"orthogonal vectors never produce a semantic hit")
        let clone=try note(next.text,10)
        cache.readings[clone.id]=cache.readings[next.id]
        try verify(ThoughtIndex([clone,next],state:cache,useMeaning:true).latestConnection==nil,"duplicate original suppressed")
        try mind.setMeaning(false)
        try await wait { mind.index.meanings.count==0 }
        try verify(mind.index.latestConnection==nil && !mind.compare(match),"turning AI off disables stale cards")
        let keywordA=try note("Coffee before bed kept me awake.",11)
        let keywordB=try note("Switching coffee to mornings helped me sleep.",12)
        let words=[keywordB,keywordA]
        mind.sync(words)
        try await wait { mind.index.latestConnection?.term=="coffee" }
        await mind.analyze(keywordA)
        try verify(total==after+1 && mind.state.readings[keywordA.id]?.semantic==nil,"keyword mode leaves GPT classification available")
        try mind.setMeaning(true)
        transport.embeddingStatus=429
        await mind.analyze(keywordB)
        try await wait { mind.index.documents==words && mind.index.latestConnection?.semantic==false }
        try verify(mind.connectionNotice.contains("429") && mind.state.readings[keywordB.id]?.thought.category=="Task","embedding limit keeps classification and word card")
        try verify(mind.errors[keywordB.id]==nil && mind.canConnectExisting(keywordB),"missing connection can be repaired separately")
        let chatCount=transport.requests.count
        transport.embeddingStatus=200
        transport.axes[keywordA.text]=3
        transport.axes[keywordB.text]=3
        mind.update { $0.readings[keywordA.id]?.done=true; $0.readings[keywordA.id]?.kept=true }
        try verify(!mind.beginBatch(words,keep:false),"older analyses require explicit backfill selection")
        try verify(mind.beginBatch(words,keep:false,connectExisting:true),"backfill queue starts on review")
        try await wait { !mind.runningBatch && mind.index.batchConnection?.semantic==true }
        try verify(mind.state.batch?.successes==2 && transport.requests.count==chatCount,"backfill calls embeddings only")
        try verify(mind.state.readings[keywordA.id]?.done==true && mind.state.readings[keywordA.id]?.kept==true,"backfill preserves user choices")
        try verify(mind.index.latestConnection?.semantic==true,"semantic result takes precedence over word match")
        mind.clearBatch()
        try verify(!mind.beginBatch(words,keep:true,connectExisting:true),"indexed history never billed again")
        let many=try note(String(repeating:"x",count:480)+"A passage from much later in the note.",18)
        let parts=SemanticStamp.passages(many)
        transport.axes[parts[0]]=4
        transport.axes[parts[1]]=3
        mind.sync([many]+words)
        await mind.analyze(many)
        try await wait { mind.index.latestConnection?.later.id==many.id }
        try verify(mind.index.latestConnection?.later.passage==parts[1],"out-of-order API rows mapped to exact later passage")
        let long=try note(String(repeating:"春",count:12500),19)
        let chunks=SemanticStamp.passages(long)
        try verify(chunks.joined().count==12000 && chunks.allSatisfy { $0.count <= 480 },"embedding scope bounded by reviewed text")
        for fault in ["shape","index","model","zero","timeout"] {
            transport.embeddingFault=fault
            do { _ = try await api.embed(first); throw LocalFailure("bad vector accepted") }
            catch let e as ThinkingError { try verify(!e.localizedDescription.contains(key),"reject or safely handle "+fault) }
        }
        transport.embeddingFault=""
        let abandoned=try note("Wait until consent survives.",25)
        mind.sync([abandoned])
        transport.embeddingDelay=true
        let ongoing=Task { await mind.analyze(abandoned) }
        try await wait { mind.state.readings[abandoned.id] != nil }
        try mind.forget()
        await ongoing.value
        try verify(!mind.configured && mind.state.readings[abandoned.id]?.semantic==nil,"late result cannot land after key removal")
        let final=total
        mind.sync(words)
        try await wait { mind.index.documents==words && mind.index.latestConnection?.term=="coffee" }
        try verify(total==final && mind.index.meanings.count==0,"key removal immediately returns to words")
        let legacy=try JSONDecoder().decode(ThoughtState.self,from:Data(#"{"readings":{},"tags":{},"rules":{},"threads":[],"automatic":true,"pending":{},"model":"demo"}"#.utf8))
        try verify(!legacy.wantsMeaning,"old automatic queues keep the one-request consent")
        transport.embeddingDelay=false
        try mind.setKey(key,model:"gpt-4.1-mini")
        let automatic=try note("An automatically analyzed idea.",30)
        mind.automatic(true)
        mind.sync([automatic],deadlines:[automatic.id:Date().addingTimeInterval(0.35)])
        mind.captured(automatic.id)
        try await Task.sleep(for:.milliseconds(55))
        try verify(total==final,"no embedding or analysis before undo expires")
        try await wait { mind.index.meanings.contains(automatic.id) }
        try verify(total==final+2 && mind.state.readings[automatic.id]?.semantic != nil,"new Focus opt-in builds semantic index after undo")
        mind.automatic(false)
        let mixedA=try note("Leave before the airport rush.",40)
        let mixedB=try note("Plan for a crowded terminal.",39)
        let mixedC=try note("Airport transfer delayed.",38)
        let mixed=[mixedA,mixedB,mixedC]
        mind.sync(mixed)
        try await wait { mind.index.documents==mixed }
        transport.embeddingStatus=403
        let deniedBaseline=transport.embeddingRequests.count
        try verify(mind.beginBatch(mixed,keep:true),"queue with restricted embedding permission")
        try await wait { !mind.runningBatch && mind.index.batchID==mind.state.batch?.id }
        try verify(transport.embeddingRequests.count==deniedBaseline+1,"no repeated embedding failures within a run")
        try verify(mind.state.batch?.successes==3 && mind.state.batch?.connectionIssue?.contains("403")==true,"all paid analyses survive embedding permission failure")
        try verify(mind.index.batchConnection?.term=="airport","failed embeddings allow word matches in history")
        mind.clearBatch()
        mind.exclude([mixedC.id],fromBatch:true)
        transport.embeddingStatus=200
        transport.axes[mixedA.text]=6
        transport.axes[mixedB.text]=6
        let repairBase=total
        try verify(mind.beginBatch(mixed,keep:false,connectExisting:true),"repair only reviewed eligible notes")
        try await wait { !mind.runningBatch && mind.index.batchConnection?.semantic==true }
        try verify(total==repairBase+2 && mind.state.readings[mixedC.id]?.semantic==nil,"excluded history stays out of embedding requests")
        try verify(mind.state.readings[mixedA.id]?.kept==true && mind.state.readings[mixedB.id]?.kept==true,"repair does not change knowledge decisions")
        mind.clearBatch()
        let chatFailure=try note("This chat request must fail.",41)
        let deniedCount=transport.embeddingRequests.count
        transport.status=401
        mind.sync([chatFailure])
        await mind.analyze(chatFailure)
        try verify(transport.embeddingRequests.count==deniedCount && mind.errors[chatFailure.id] != nil,"no embedding after failed GPT request")
        transport.status=200
        let interrupted=try note("Only send one request for this interrupted approval.",42)
        transport.delay=true
        mind.sync([interrupted])
        let interrupt=Task {await mind.analyze(interrupted)}
        try await wait {mind.jobs.contains(interrupted.id)}
        try mind.setMeaning(false)
        await interrupt.value
        try verify(transport.embeddingRequests.count==deniedCount && mind.state.readings[interrupted.id] != nil,"changing privacy settings prevents an outstanding second call")
        transport.delay=false
        let left=try note("Keep reading by the sunlit window.",70)
        let right=try note("Morning daylight helps me finish a book.",71)
        func controlledPair(_ similarity:Float) throws -> NoteConnection? {
            var state=ThoughtState()
            for doc in [left,right] {
                var v=[Float](repeating:0,count:SemanticStamp.dimensions)
                v[0] = doc.id==left.id ? 1 : similarity
                v[1] = doc.id==left.id ? 0 : sqrt(1-similarity*similarity)
                let summary=Thought(title:"Example",category:"Idea",takeaway:"Check",topics:["Demo"],action:"",due:"")
                state.readings[doc.id]=Reading(fingerprint:doc.fingerprint,thought:summary,semantic:try SemanticStamp([v]))
            }
            return ThoughtIndex([right,left],state:state,useMeaning:true).latestConnection
        }
        try verify(try controlledPair(0.65)?.semantic==true,"non-identical directions with strong cosine link")
        try verify(try controlledPair(0.49)==nil,"weak similarity stays below the threshold")
        print("SEMANTIC_OK",count)
    }
}
