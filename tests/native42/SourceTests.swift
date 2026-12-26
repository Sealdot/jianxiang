import Foundation
import AppKit
import PDFKit
import Vision
import CoreText

private final class Count { var visits=0 }
private final class SampleVault:PersonalKeyStore {
    var value:String?
    func read() throws -> String? { value }
    func replace(_ value:String) throws { self.value=value }
    func remove() throws { value=nil }
}
private final class Replies {
    var seen=[URLRequest]()
    var fail=false
    func call(_ req:URLRequest) async throws -> (Data,Int) {
        seen.append(req)
        if req.httpMethod=="GET" { return (Data(),401) }
        if fail { return (Data(),403) }
        let data=try JSONSerialization.jsonObject(with:req.httpBody!) as! [String:Any]
        if let input=data["input"] as? [String] {
            let result=input.indices.map { i -> [String:Any] in
                var v=[Float](repeating:0,count:256);v[3]=1;return ["index":i,"embedding":v]
            }
            return (try JSONSerialization.data(withJSONObject:["model":data["model"]!,"data":result]),200)
        }
        let content=data["messages"] as! [[String:Any]]
        var text=#"{"title":"Wind patterns","category":"Reference","takeaway":"Offshore wind peaked in June.","topics":["Wind"],"action":"","due":""}"#
        if content.last?["content"] is [Any] { text="A printed book cover." }
        return (try JSONSerialization.data(withJSONObject:["choices":[["finish_reason":"stop","message":["content":text]]]]),200)
    }
}

@main enum SourceTests {
    static var count=0
    static func check(_ yes:Bool,_ label:String) throws {
        guard yes else { throw ThinkingError("Failed: "+label) }
        count+=1;print("PASS",label);fflush(stdout)
    }
    static let wechat=URL(string:"https://mp.weixin.qq.com/s/sample?scene=2")!
    static let web=URL(string:"https://example.org/blog")!
    static let article="<html><head><title>Wind</title></head><body><nav>Other pages</nav><article><h1>Wind patterns</h1><p>Offshore wind peaked in June &amp; July.</p><script>Discard</script></article></body></html>"
    static let wx="<html><body><h1 id='activity-name'>风电观察</h1><div id='js_content' style='visibility:hidden'><section>今年六月沿海风力增长，海上风电装机容量继续提高。</section><p>这是一份长期观察记录。</p></div><footer>作者推荐</footer></body></html>"
    static func pdf(_ url:URL) throws {
        var box=CGRect(x:0,y:0,width:550,height:640)
        let cg=CGContext(url as CFURL,mediaBox:&box,nil)!
        for title in ["Wind patterns in June","Solar demand in July"] {
            cg.beginPDFPage(nil)
            let line=CTLineCreateWithAttributedString(NSAttributedString(string:title,attributes:[.font:NSFont.systemFont(ofSize:21)]))
            cg.textPosition=CGPoint(x:30,y:500);CTLineDraw(line,cg)
            cg.endPDFPage()
        }
        cg.closePDF()
    }
    @MainActor static func linkFlow(_ store:LocalStore,_ image:URL) async throws {
        let fixture=Replies(), vault=SampleVault()
        let api=PersonalGPT(vault:vault,transport:fixture.call)
        let session=ThinkingSession(root:store.root,api:api)
        let base="https://mp.weixin.qq.com/s/"
        let long=URL(string:base+"?__biz=ABC%3D&mid=123&idx=1&sn=abc123")!
        try check(WeChatPage.matches(URL(string:base+"sample?scene=888")!,original:wechat),"same article with new scene")
        try check(WeChatPage.matches(URL(string:long.absoluteString+"&scene=4")!,original:long),"preserve all long identity fields")
        for url in [base+"other","https://mp.weixin.qq.com.other.org/s/sample","https://fake@mp.weixin.qq.com/s/sample","http://mp.weixin.qq.com/s/sample","https://mp.weixin.qq.com/mp/wappoc_appmsgcaptcha"] {
            try check(!WeChatPage.matches(URL(string:url)!,original:wechat),"reject wrong import target")
        }
        try check(!WeChatPage.matches(URL(string:long.absoluteString+"&mid=123")!,original:long),"reject duplicate identity fields")
        let block="<html><h1 id='activity-name'>Post title</h1><p id='js_text_desc'></p><script>"
        let field="content_noencode: JsDecode('A\\x20quote\\x3a \\'Hello\\' \\uD83C\\uDF31 &amp; more')"
        let text=try PageText.parse(Data((block+field+"</script></html>").utf8),wechat).page
        try check(text.body=="A quote: 'Hello' 🌱 & more","decode literal and Unicode, no script execution")
        for raw in [block+field+",content_noencode: JsDecode('different text')</script>",block+"content_noencode: JsDecode('bad\\xGGsad')</script>","<div id='js_verify'>Verify</div>"+wx,"<div id='js_content'>环境异常，完成验证后继续访问。请您等待三秒稍后再试。</div>"] {
            let page=try? PageText.parse(Data(raw.utf8),wechat)
            try check(page==nil,"ambiguous, malformed or challenge content rejected")
        }
        func save(_ s:String) throws -> LibraryRow {
            var draft=PhoneDraft();draft.edit(s)
            return LibraryRow(record:try draft.commit(to:store),store:store)
        }
        func now(_ row:LibraryRow)->LibraryRow { LibraryRow(record:row.record,store:store) }
        let a=try save(base+"one"),blocked=try save(base+"gate"),other=try save("https://example.org/article")
        let deleted=try save(base+"removed"),excluded=try save("https://example.org/excluded")
        let oldText=ItemPart(id:ShareImport.newPartID(),kind:"text",position:0,text:"Old note\n"+base+"legacy")
        let photo=ItemPart(id:ShareImport.newPartID(),kind:"image",position:1,filename:"book.png",mime:"image/png")
        let mixed=LibraryRow(record:try ShareImport.save([.init(part:oldText,file:nil),.init(part:photo,file:image)],note:"",store:store),store:store)
        try check(mixed.linkFiles.count==1 && mixed.sources.count==2 && mixed.media.contains("Link"),"derive inline URL in historical mixed item")
        var copy=SourceCopy()
        copy.order=[photo.id]
        copy.pages[photo.id]=SourcePage("","Previously extracted image text","Image text")
        try copy.save(mixed.record,in:store)
        let multi=try save("My comment\n"+base+"gate2\nhttps://example.org/multi")
        let rows=[blocked,a,deleted,other,excluded,mixed,multi]
        for (redirect,mime) in [(wechat,"text/plain"),(URL(string:base+"changed")!,"text/html")] {
            let unexpected=SourceReader(download:{ _ in (Data(wx.utf8),redirect,mime) })
            let read=try? await unexpected.extract(.init(id:"wx",url:wechat,kind:"Link"))
            try check(read==nil,"WeChat redirects and MIME mismatches cannot be analyzed as plain text")
        }
        let before=try rows.map { try Data(contentsOf:store.file($0.record,"commit.json")) }
        let visits=Count()
        let reader=SourceReader(download:{ url in
            visits.visits+=1
            let html:String
            if url.path.contains("gate") { html="<div id='js_verify'>环境异常</div>" }
            else if url.path.hasSuffix("removed") { html="<title>该内容暂时无法查看</title><body>该内容暂时无法查看</body>" }
            else { html=url.host==wechat.host ? wx : article }
            return (Data(html.utf8),url,"text/html")
        })
        try session.configure(ModelService.openAI.profile,key:"fixture-only-key-421",model:"gpt-4.1-mini")
        try session.setMeaning(false)
        session.sync(rows.map { now($0).note })
        _=session.update { $0.excludedFromBatch=[excluded.id] }
        try check(session.startSources(rows+[a],store:store,analyze:true,vision:false,keep:true,linksOnly:true,reader:reader,refresh:{}),"start one-tap historical workflow")
        await session.sourceWork?.value
        let run=session.state.sourceRun!
        try check(run.completed==3 && run.failures.count==3 && visits.visits==7,"skip exclusions and duplicates, continue past blocked link")
        try check(run.linksOnly==true && run.analyzedIDs?.count==3 && run.retryable.isEmpty,"links-only mode saved, verification not retried")
        try check(fixture.seen.count==3 && session.state.readings[a.id]?.kept==true && session.state.readings[blocked.id]==nil,"only available sources reach Knowledge")
        try check(now(mixed).copy.pages[photo.id]==copy.pages[photo.id] && now(mixed).note.text.contains("风力增长"),"retain saved OCR, add legacy content")
        try check(now(deleted).importLinks.isEmpty && now(deleted).refreshableLinks.isEmpty && now(blocked).importLinks.count==1,"unavailable vs verification")
        let page=try PageText.parse(Data(wx.utf8),wechat).page
        let file=blocked.linkFiles[0]
        let refused=try? session.importArticle(page,url:wechat,file:file,row:blocked,store:store)
        try check(refused==nil && now(blocked).copy.pages.isEmpty,"reject mismatched article without changing original")
        let approved=try session.importArticle(page,url:file.url,file:file,row:now(blocked),store:store)
        let second=now(multi).importLinks[0]
        let combined=try session.importArticle(page,url:second.url,file:second,row:now(multi),store:store)
        try check(approved.copy.warning==nil && combined.copy.pages.count==2 && combined.note.text.contains("June"),"write confirmed import to the matching link only")
        try check(fixture.seen.count==3 && session.state.sourceRun?.retryable.count==2,"approval alone never sends data")
        let reopened=ThinkingSession(root:store.root,api:api)
        let updated=rows.map(now)
        reopened.sync(updated.map(\.note))
        try check(reopened.startSources(updated,store:store,analyze:false,vision:false,keep:false,retry:true,reader:reader,refresh:{}),"resume confirmed imports from disk")
        await reopened.sourceWork?.value
        try check(visits.visits==7 && fixture.seen.count==5 && reopened.state.sourceRun?.completed==5,"analyze two confirmed articles without new visits")
        try check(reopened.startSources(updated,store:store,analyze:true,vision:false,keep:true,linksOnly:true,reader:reader,refresh:{}),"repeat link refresh")
        await reopened.sourceWork?.value
        try check(visits.visits==11 && fixture.seen.count==5,"skip unchanged analysis, confirmed URLs and removed pages")
        try reopened.addSourceText("User supplied original",to:now(other),store:store)
        try check(reopened.startSources([now(other)],store:store,analyze:false,vision:false,keep:false,linksOnly:true,reader:reader,refresh:{}),"manual copy retained without revisit")
        await reopened.sourceWork?.value
        try check(visits.visits==11 && now(other).copy.supplement=="User supplied original","no new visits for manual copy")
        let after=try rows.map { try Data(contentsOf:store.file($0.record,"commit.json")) }
        try check(before==after,"imports never mutate saved manifests")
        print("LINK_FLOW_OK",count)
    }
    @MainActor static func archiveFlow(_ store:LocalStore, _ samples:URL) async throws {
        let vault=SampleVault(),fixture=Replies()
        let session=ThinkingSession(root:store.root,api:PersonalGPT(vault:vault,transport:fixture.call))
        let source = [
            "https://mp.weixin.qq.com/s/KDWh_qGpFN5Vu1TR9t30Mw":"art1",
            "https://mp.weixin.qq.com/s/tr38EieqyftubIx2FMWUWw":"art2",
            "https://mp.weixin.qq.com/s/SbB40tES2MrfoNaIPima5A":"art3",
            "https://mp.weixin.qq.com/s/NJgNozEXo47KCvmRL4hDiw":"art4",
            "https://mp.weixin.qq.com/s/o0tunrGKXwJxw4LZujRQdg":"text",
            "https://mp.weixin.qq.com/s/WCRB9bOQkbmbOhzV_VIgTQ":"text2",
            "https://mp.weixin.qq.com/s/VlaL4N1uyIBL3nzgKuthjA":"text3",
            "https://mp.weixin.qq.com/s/6Hi4vLqG1wUn7alXzLaEkA":"text4",
            "https://mp.weixin.qq.com/s/JJyPUpHLM2bGvfk5FNvTUA":"photo",
            "https://mp.weixin.qq.com/s/cTE_F-n1b2Vav4NdyrT3WA":"photo2",
            "https://mp.weixin.qq.com/s/kfKEK9l-JDdOQ_NpE2hpLQ":"photo3",
            "https://mp.weixin.qq.com/s/bnIrEJqZdqsAejV2o6XcsA":"photo4",
            "https://mp.weixin.qq.com/s/IeR0bKDttmpFLlXj3-lKiw":"photo5",
            "https://mp.weixin.qq.com/s/verificationFixture":"verification",
            "https://mp.weixin.qq.com/s/goneFixture":"gone",
            "https://mp.weixin.qq.com/s/unavailableFixture":"unavailable"
        ]
        let rows=try source.keys.sorted().map { address in
            var draft=PhoneDraft();draft.edit(address)
            return LibraryRow(record:try draft.commit(to:store),store:store)
        }
        let fetched=Count()
        let reader=SourceReader(download:{ url in
            guard let file=source[url.absoluteString] else {throw ThinkingError.invalid}
            fetched.visits+=1
            return (try Data(contentsOf:samples.appendingPathComponent(file+".html")),url,"text/html")
        })
        try session.configure(ModelService.openAI.profile,key:"fixture-only-key-421",model:"gpt-4.1-mini")
        try session.setMeaning(true)
        session.sync(rows.map(\.note))
        try check(session.startSources(rows,store:store,analyze:true,vision:false,keep:true,linksOnly:true,reader:reader,refresh:{}),"start saved public pages with analysis")
        await session.sourceWork?.value
        guard let run=session.state.sourceRun else { throw ThinkingError.invalid }
        try check(run.completed==13 && run.manual.count==3 && run.failures.count==3 && fetched.visits==16,"13 extracted and 3 blocked")
        let notes=rows.map { LibraryRow(record:$0.record,store:store) }
        try check(notes.flatMap(\.importLinks).count==1,"one verification in waiting list")
        let payloads=try fixture.seen.filter { $0.url?.path.hasSuffix("/chat/completions")==true }.map { req in
            let body=try JSONSerialization.jsonObject(with:req.httpBody!) as! [String:Any]
            return (body["messages"] as! [[String:Any]]).last?["content"] as? String ?? ""
        }
        try check(payloads.count==13 && fixture.seen.count==26,"13 simulated analysis and 13 embeddings requests")
        for note in notes where !note.copy.text.isEmpty {
            let reading=session.state.readings[note.id]
            try check(reading?.kept==true && reading?.semantic != nil && reading?.fingerprint==note.note.fingerprint && payloads.contains(where:{ $0.contains(String(note.copy.ordered.first!.body.prefix(45))) }),"body sent and insights saved · "+note.sourceLabel)
        }
        try check(session.startSources(notes,store:store,analyze:true,vision:false,keep:true,linksOnly:true,reader:reader,refresh:{}),"repeat archived pages")
        await session.sourceWork?.value
        try check(fetched.visits==29 && fixture.seen.count==26,"no duplicate analysis or gate visits")
        print("ARCHIVE_FLOW_OK",count)
    }
    @MainActor static func main() async throws {
        let root=URL(fileURLWithPath:ProcessInfo.processInfo.environment["JX_ACCEPT_CONTAINER"]!)
        let store=try LocalStore.open()
        precondition(store.root.path.hasPrefix(root.path))
        if CommandLine.arguments.count==4 && CommandLine.arguments[2]=="--archives" {
            try await archiveFlow(store,URL(fileURLWithPath:CommandLine.arguments[3]))
            return
        }
        if CommandLine.arguments.contains("--link-flow") {
            try await linkFlow(store,URL(fileURLWithPath:CommandLine.arguments[1]))
            return
        }
        let vault=SampleVault(),fixture=Replies()
        let client=PersonalGPT(vault:vault,transport:fixture.call)
        let mind=ThinkingSession(root:store.root,api:client)
        let link=try PageText.parse(Data(wx.utf8),wechat).page
        try check(link.title=="风电观察" && link.body.contains("风力增长") && !link.body.contains("推荐"),"WeChat public HTML body")
        let post=try PageText.parse(Data(article.utf8),web).page
        try check(post.body.contains("June & July") && !post.body.contains("Discard") && !post.body.contains("Other pages"),"article, entities, scripts and menus")
        for (host,html) in [(wechat,"<body>环境异常</body>"),(web,"<html><head><title>Access Denied</title></head><body><main>Sign in to continue to our long article.</main></body></html>"),(web,"<video src='/a.mp4'></video>"),(web,"<title>Title only</title>")] {
            var blocked=false
            do { _=try PageText.parse(Data(html.utf8),host) } catch { blocked=true }
            try check(blocked,"reject gate, missing captions or title-only page")
        }
        let video=SourceReader(download:{ url in
            let html="<video><track kind='captions' src='/c.vtt'></video>"
            let vtt="WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nWind rose\n\n00:00:02.000 --> 00:00:06.000\nWind rose\nLater it fell."
            return url.path=="/c.vtt" ? (Data(vtt.utf8),url,"text/vtt") : (Data(html.utf8),url,"text/html")
        })
        let track=try await video.extract(.init(id:"1",url:web,kind:"Link"))
        try check(track.body=="Wind rose\nLater it fell.","video resolves relative WebVTT & removes duplicates")
        let embedded=try PageText.parse(Data(#"<script type="application/ld+json">{"@type":"VideoObject","transcript":"Wind changes in June."}</script>"#.utf8),web)
        try check(embedded.page.kind=="Transcript","structured transcript")
        for u in ["http://example.org","https://localhost/","file:///etc/hosts","https://127.0.0.1/path","https://[::1]","https://home.local","https://abc@site.example","https://example.com:8000"] {
            try check(!PublicPage.acceptable(URL(string:u)!),"block unsafe address")
        }
        let image=URL(fileURLWithPath:CommandLine.arguments[1])
        let photo=try await SourceReader().extract(.init(id:"book",url:image,kind:"Image"))
        try check(!photo.body.isEmpty,"offline Vision OCR · \(photo.body.count) characters")
        let pdfURL=root.appendingPathComponent("test.pdf")
        try pdf(pdfURL)
        let pages=try await SourceReader().extract(.init(id:"p",url:pdfURL,kind:"PDF"))
        try check(pages.body.contains("June") && pages.body.contains("July"),"real PDFKit two pages")
        let scanURL=root.appendingPathComponent("scan.pdf")
        var rect=CGRect(x:0,y:0,width:800,height:570)
        let scan=CGContext(scanURL as CFURL,mediaBox:&rect,nil)!
        scan.beginPDFPage(nil)
        scan.draw(BookOCR.thumbnail(image,maxPixels:1800)!,in:rect)
        scan.endPDFPage();scan.closePDF()
        let page=try SourceReader.pdf(PDFDocument(url:scanURL))
        try check(page.body.contains("朝花夕拾"), "scanned PDF OCR finds the book title")
        let bitmap = BookOCR.thumbnail(image, maxPixels: 1800)!
        var attempts = [Int]()
        let recoveredOCR = try BookOCR.readImage(bitmap) { request, scan in
            attempts.append(request.revision)
            if attempts.count == 1 { throw BookOCR.Unavailable() }
            try VNImageRequestHandler(cgImage: scan).perform([request])
        }
        try check(attempts.count == 2 && Set(attempts).count == 2 && recoveredOCR.text.contains("朝花夕拾"),
                  "a real offline fallback reads the same original after a simulated Vision failure")
        var failures = 0
        do {
            _ = try BookOCR.readImage(bitmap) { _, _ in failures += 1; throw BookOCR.Unavailable() }
            throw LocalFailure("Expected a retryable recognition error.")
        } catch is BookOCR.Unavailable {
            try check(failures == 2, "two engine failures stay retryable and never look like a blank page")
        }
        var blanks = 0
        let blank = try BookOCR.readImage(bitmap) { _, _ in blanks += 1 }
        try check(blank.text.isEmpty && blanks == 1, "do not retry a genuinely empty result")
        func save(_ raw:String)throws->LibraryRow {
            var draft=PhoneDraft();draft.edit(raw)
            return LibraryRow(record:try draft.commit(to:store),store:store)
        }
        func attachment(_ kind:String,_ file:URL,_ mime:String)throws->LibraryRow {
            let part=ItemPart(id:ShareImport.newPartID(),kind:kind,position:0,filename:file.lastPathComponent,mime:mime)
            return LibraryRow(record:try ShareImport.save([.init(part:part,file:file)],note:"",store:store),store:store)
        }
        let txt=try save("Remember to compare wind speed on Monday."),legacy=try save(wechat.absoluteString),blog=try save(web.absoluteString)
        let mixed=try save("For my report\n"+web.absoluteString)
        let book=try attachment("image",image,"image/png"),pdf=try attachment("pdf",pdfURL,"application/pdf")
        let bad=try save("https://example.org/gate")
        let rows=[txt,legacy,blog,mixed,book,pdf,bad]
        func reload()->[LibraryRow] { rows.map { LibraryRow(record:$0.record,store:store) } }
        let before=try rows.map { try Data(contentsOf:store.file($0.record,"commit.json")) }
        try check(txt.note.text.contains("Monday") && mixed.note.text.contains("report") && legacy.note.text.isEmpty,"4.1 text, mixed & old link inputs")
        let countWeb=Count()
        let reader=SourceReader(download:{ url in
            countWeb.visits+=1
            if url.path=="/gate" { throw URLError(.timedOut) }
            return (Data((url.host==wechat.host ? wx : article).utf8),url,"text/html")
        })
        mind.sync(rows.map(\.note))
        try check(mind.startSources([legacy,blog,mixed,book,pdf,bad],store:store,analyze:false,vision:false,keep:false,reader:reader,refresh:{}),"offline batch starts")
        await mind.sourceWork?.value
        let updated=reload()
        try check(mind.state.sourceRun?.completed==5 && mind.state.sourceRun?.failures.count==1,"mixed batch isolates failed website")
        try check(fixture.seen.isEmpty && updated[1].note.text.contains("沿海") && updated[3].note.text.contains("For my report") && updated[3].note.text.contains("June"),"no key, retained comment, extracted article")
        try check(updated[4].note.text.count>0 && updated[5].match("July") != nil && updated[4].match(String(photo.body.prefix(3))) != nil,"OCR and PDF in search and AI text")
        let old=try ThoughtState.read(store.root)
        try check(old.sourceRun?.completed==5,"durable report")
        try check(mind.startSources(updated,store:store,analyze:false,vision:false,keep:false,retry:true,reader:SourceReader(download:{ url in (Data(article.utf8),url,"text/html") }),refresh:{}),"retry only failed")
        await mind.sourceWork?.value
        try check(mind.state.sourceRun?.completed==6 && mind.state.sourceRun?.failures.isEmpty==true,"retry finished")
        try check(mind.startSources([blog],store:store,analyze:false,vision:false,keep:false,reader:SourceReader(download:{ _ in throw URLError(.timedOut) }),refresh:{}),"reread after network failure")
        await mind.sourceWork?.value
        try check(reload()[2].note.text.contains("June") && reload()[2].copy.warning != nil,"failed refresh keeps previous text")
        let models:[ModelService]=[.openAI,.deepSeek,.qwen,.doubao,.custom]
        let key="fixture-only-key-420"
        var scopes=Set<String>()
        for service in models {
            var profile=service.profile
            if service == .custom { profile.customBase="https://models.example.org/api/v1" }
            scopes.insert(DeviceKey(libraryRoot:root,scope:profile.scope).account)
            try mind.configure(profile,key:key,model:service.model.isEmpty ? "demo-model" : service.model)
            try await mind.checkNetwork()
            let probe=fixture.seen.last!
            try check(probe.url?.absoluteString==profile.base+"/models" && probe.httpMethod=="GET" && probe.value(forHTTPHeaderField:"Authorization")==nil,"anonymous probe \(service.rawValue)")
            try await mind.testConnection()
            let call=fixture.seen.last!
            let body=try JSONSerialization.jsonObject(with:call.httpBody!) as! [String:Any]
            try check(call.url?.absoluteString==profile.base+"/chat/completions" && call.value(forHTTPHeaderField:"Authorization")=="Bearer "+key && body["model"] as? String == mind.state.model,"chat request \(service.rawValue)")
        }
        try check(scopes.count==5,"five isolated Keychain scopes")
        for raw in ["http://demo.com/v1","https://key@demo.com/v1","https://demo.com/v1?token=private","file:///tmp"] {
            var invalid=false
            do { try ServiceProfile(service:.custom,customBase:raw).validate() } catch { invalid=true }
            try check(invalid,"reject untrusted base")
        }
        var invalid=false
        do { try PersonalGPT.validate(model:"gpt") } catch { invalid=true }
        try check(invalid,"reject incomplete model ID")
        try mind.configure(ModelService.qwen.profile,key:key,model:"qwen-plus")
        try mind.setMeaning(true)
        let note=NoteInput(id:"long",date:nil,title:"long",text:String(repeating:"June wind ",count:1050))
        let stamp=try await mind.client(mind.state.profile).embed(note)
        try check(stamp.matches(mind.state.profile.vectorSpace) && !stamp.compatible && stamp.decode(count:SemanticStamp.passages(note).count,space:mind.state.profile.vectorSpace) != nil,"provider-specific vectors and chunk limits")
        mind.sync(reload().map(\.note))
        try check(mind.startSources([legacy,blog,book,pdf],store:store,analyze:true,vision:true,keep:true,reader:reader,refresh:{}),"analyze extracted history")
        await mind.sourceWork?.value
        try check(mind.state.sourceRun?.completed==4 && mind.state.readings.count==4 && mind.state.readings[book.id]?.kept==true,"history insights retained")
        try check(fixture.seen.compactMap(\.httpBody).contains { String(decoding:$0,as:UTF8.self).contains("image_url") } && reload()[4].copy.text.contains("printed book"),"opt-in resized vision request and text")
        try check(fixture.seen.compactMap(\.httpBody).contains { String(decoding:$0,as:UTF8.self).contains("风力增长") },"body reaches model, not just address")
        mind.tag("Manual",note:legacy.id)
        let prior=mind.state.readings[legacy.id]?.fingerprint
        let beforeRepeat=fixture.seen.count
        try check(mind.startSources([legacy],store:store,analyze:true,vision:false,keep:false,reader:reader,refresh:{}),"repeat unchanged source")
        await mind.sourceWork?.value
        try check(beforeRepeat==fixture.seen.count,"unchanged source skips repeated chat and embedding")
        fixture.fail=true
        try check(mind.startSources([legacy,blog],store:store,analyze:true,vision:false,keep:false,force:true,reader:reader,refresh:{}),"start explicit analysis refresh")
        await mind.sourceWork?.value
        try check(mind.state.sourceRun?.remaining==[blog.id] && mind.state.readings[legacy.id]?.fingerprint==prior,"HTTP 403 pauses queue and preserves prior result")
        fixture.fail=false
        try check(mind.startSources(reload(),store:store,analyze:true,vision:false,keep:false,resume:true,reader:reader,refresh:{}),"resume waiting")
        await mind.sourceWork?.value
        try check(mind.state.sourceRun?.completed==1 && mind.state.sourceRun?.failures.count==1,"resume skips previous failure")
        let beforeRetry=countWeb.visits
        try check(mind.startSources(reload(),store:store,analyze:true,vision:false,keep:false,retry:true,reader:reader,refresh:{}),"explicitly retry failed analysis")
        await mind.sourceWork?.value
        try check(mind.state.readings[legacy.id]?.kept==true && mind.state.tags[legacy.id]?.isEmpty==false,"saved knowledge and manual tags survive refresh")
        try check(beforeRetry==countWeb.visits,"failed analysis retries from saved body without revisiting site")
        let gate=try save("https://mp.weixin.qq.com/s/recover")
        let two=try save("Short comment\nhttps://mp.weixin.qq.com/s/locked\nhttps://example.org/article")
        let long=try save("https://example.org/long")
        mind.sync((reload()+[gate,two,long]).map(\.note))
        let blocked=SourceReader(download:{ url in
            countWeb.visits+=1
            return (Data((url.host==wechat.host ? "<body>环境异常</body>" : (url.path=="/long" ? "<article>"+String(repeating:"pages ",count:9300)+"</article>" : article)).utf8),url,"text/html")
        })
        try check(two.textOnly && two.coverage?.contains("note only")==true,"comment with unread sources has explicit scope")
        try check(mind.startSources([gate,two,long],store:store,analyze:false,vision:false,keep:false,reader:blocked,refresh:{}),"gated mixed and long articles")
        await mind.sourceWork?.value
        let part=LibraryRow(record:two.record,store:store)
        let clipped=LibraryRow(record:long.record,store:store)
        try check(mind.state.sourceRun?.completed==1 && mind.state.sourceRun?.failures.count==2 && part.sourceLabel.contains("1 of 2"),"one blocked link out of two is not complete")
        try check(clipped.coverage?.contains("12,000")==true && clipped.coverage?.contains("Partial")==true,"clipped and sent length visible")
        let beforeFix=countWeb.visits
        try check(mind.state.sourceRun?.retryable.isEmpty==true,"no automatic retry of verification gates")
        try mind.addSourceText("Weather data from a public report",to:gate,store:store)
        try mind.addSourceText("Other public wind observations",to:two,store:store)
        let recovered=LibraryRow(record:gate.record,store:store)
        try check(mind.state.sourceRun?.failures.isEmpty==true && mind.state.sourceRun?.completed==3 && mind.eligibleForBatch(recovered.note) && countWeb.visits==beforeFix,"pasted text resolves report with zero new visits")
        let offline=SourceReader(download:{ _ in countWeb.visits+=1;throw URLError(.notConnectedToInternet) })
        var many=[LibraryRow]()
        for n in 0..<20 { many.append(try save("https://example.org/offline/\(n)")) }
        mind.sync((reload()+many).map(\.note))
        try check(mind.startSources(many,store:store,analyze:false,vision:false,keep:false,reader:offline,refresh:{}),"offline 20 links")
        await mind.sourceWork?.value
        try check(mind.state.sourceRun?.remaining.count==18 && countWeb.visits==beforeFix+2,"two connection failures pause the queue")
        try check(mind.startSources([blog],store:store,analyze:false,vision:false,keep:false,single:true,reader:reader,refresh:{}),"one note independent of waiting queue")
        await mind.sourceWork?.value
        try check(mind.singleRun?.completed==1 && mind.state.sourceRun?.remaining.count==18,"single read preserves old batch")
        let delay=SourceReader(download:{ url in try await Task.sleep(for:.seconds(3)); return (Data(wx.utf8),url,"text/html") })
        try check(mind.startSources([legacy,blog],store:store,analyze:true,vision:false,keep:true,reader:delay,refresh:{}),"start interruptible batch")
        try await Task.sleep(for:.milliseconds(80));mind.pauseSources()
        let reopened=ThinkingSession(root:store.root,api:client)
        try check(reopened.state.sourceRun?.failures.count==1 && reopened.state.sourceRun?.remaining.count==1 && !reopened.readingSources,"pause and restart never replay")
        let after=try rows.map { try Data(contentsOf:store.file($0.record,"commit.json")) }
        try check(before==after,"source manifests unchanged")
        let fresh=try save("https://example.org/new-focus")
        mind.sync((reload()+[fresh]).map(\.note))
        let calls=fixture.seen.count
        mind.automatic(true)
        mind.captureSources(fresh,store:store,reader:reader,refresh:{})
        await mind.captureWork[fresh.id]?.value
        try check(fixture.seen.count==calls && SourceCopy.read(fresh.id,in:store).text.isEmpty,"old auto-analysis does not authorize visits or uploads")
        mind.update { $0.autoReadLinks=true }
        mind.captureSources(fresh,store:store,reader:reader,refresh:{})
        await mind.captureWork[fresh.id]?.value
        try check(fixture.seen.count==calls && SourceCopy.read(fresh.id,in:store).text.contains("June"),"opt-in site visit without AI")
        let another=try save("https://example.org/next-focus")
        mind.sync((reload()+[another]).map(\.note))
        mind.update { $0.analyzeSources=true }
        mind.captureSources(another,store:store,reader:reader,refresh:{})
        await mind.captureWork[another.id]?.value
        for _ in 0..<100 {
            if mind.state.readings[another.id] != nil && mind.jobs.isEmpty { break }
            try await Task.sleep(for:.milliseconds(30))
        }
        try check(mind.state.readings[another.id] != nil && fixture.seen.count==calls+2,"extracted text sends only after separate opt-in")
        try mind.configure(ModelService.deepSeek.profile,key:key,model:"deepseek-v4-flash")
        try check(!mind.state.automatic && mind.state.analyzeSources != true && !mind.meaningEnabled,"switching provider revokes automatic uploads")
        try check(!mind.startSources(reload(),store:store,analyze:false,vision:false,keep:false,resume:true,reader:reader,refresh:{}),"do not resume paid work across providers")
        let other=try LocalStore(root:root.appendingPathComponent("second"))
        try check(SourceCopy.read(blog.id,in:other).text.isEmpty,"derived text isolated by library")
        let stateFile=try String(contentsOf:ThoughtState.url(store.root),encoding:.utf8)
        try check(!stateFile.contains(key) && !stateFile.contains("base64,"),"no secrets or image request in state")
        print("SOURCE_TESTS_OK",count)
    }
}
