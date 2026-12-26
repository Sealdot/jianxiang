import Foundation
import Darwin
import libxml2

// No WebView, logged-in browser state, user prompts, scripts, pixels or subresources.
// Redirects and subtitle requests get the same checks as the pasted address.
private final class StopRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
                    newRequest request:URLRequest,completionHandler:@escaping (URLRequest?)->Void) { completionHandler(nil) }
}
enum PublicPage {
    static func htmlLimit(_ url:URL) -> Int { WeChatPage.trusted(url) ? 6_000_000 : 3_000_000 }
    static func acceptable(_ url:URL) -> Bool {
        guard url.scheme?.lowercased()=="https",url.user==nil,url.password==nil,url.port==nil || url.port==443,
              let host=url.host?.lowercased(),host.contains("."),!host.hasSuffix(".local"),
              !host.hasSuffix(".internal"),!host.hasSuffix(".localhost"),host.last?.isLetter==true,
              host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0==45 || $0==46 })
        else { return false }
        return true
    }
    private static func routable(_ host:String) throws {
        var info:UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host,nil,nil,&info)==0,let first=info else { throw URLError(.cannotFindHost) }
        defer { freeaddrinfo(first) }
        var cur = info, found = false
        while let ai=cur?.pointee {
            cur=ai.ai_next
            let blocked=ThinkingError("Private network addresses are not read.")
            if ai.ai_family==AF_INET {
                let n=ai.ai_addr.withMemoryRebound(to:sockaddr_in.self,capacity:1){ UInt32(bigEndian:$0.pointee.sin_addr.s_addr) }
                let a=n>>24,b=(n>>16)&255
                if [0,10,127].contains(a) || a>=224 || (a==169 && b==254) || (a==172 && (16...31).contains(b)) ||
                    (a==192 && (b==168 || b==0)) || (a==100 && (64...127).contains(b)) || (a==198 && (18...19).contains(b)) { throw blocked }
                found=true
            } else if ai.ai_family==AF_INET6 {
                let ip=ai.ai_addr.withMemoryRebound(to:sockaddr_in6.self,capacity:1){ $0.pointee.sin6_addr }
                guard withUnsafeBytes(of:ip,{ $0[0] & 0xe0 == 0x20 }) else { throw blocked }
                found=true
            }
        }
        guard found else { throw ThinkingError("Could not find a public address.") }
    }
    static func fetch(_ original:URL) async throws -> (Data,URL,String) {
        var url=original
        let config=URLSessionConfiguration.ephemeral
        config.httpCookieStorage=nil;config.urlCredentialStorage=nil;config.urlCache=nil
        config.timeoutIntervalForResource=24
        let client=URLSession(configuration:config,delegate:StopRedirects(),delegateQueue:nil)
        defer { client.invalidateAndCancel() }
        for _ in 0..<5 {
            try Task.checkCancellation()
            guard acceptable(url),let host=url.host else { throw MissingSourceText("Use a public HTTPS link or add text manually.") }
            try routable(host)
            var req=URLRequest(url:url,timeoutInterval:14)
            req.setValue("text/html, application/xhtml+xml, text/vtt, text/plain, application/pdf",forHTTPHeaderField:"Accept")
            let (bytes,response)=try await client.bytes(for:req)
            guard let http=response as? HTTPURLResponse else { throw ThinkingError("No readable web response.") }
            if (300...399).contains(http.statusCode),let location=http.value(forHTTPHeaderField:"Location"),
               let next=URL(string:location,relativeTo:url)?.absoluteURL {
                bytes.task.cancel()
                if WeChatPage.trusted(original) {
                    if WeChatPage.isChallenge(next) { throw WeChatPage.verification }
                    guard WeChatPage.matches(next,original:original) else { throw WeChatPage.missing }
                }
                url=next;continue
            }
            guard http.statusCode==200 else { throw ThinkingError("Site returned HTTP \(http.statusCode). Open the original or add text.") }
            let mime=response.mimeType?.lowercased() ?? ""
            guard !mime.hasPrefix("video/"),!mime.hasPrefix("audio/") else { throw MissingSourceText("No captions on a direct media file. Paste a transcript.") }
            let limit=mime=="application/pdf" ? 12_000_000 : htmlLimit(url)
            let large=ThinkingError("Too large to read. Paste an excerpt instead.")
            guard response.expectedContentLength<=limit else { throw large }
            var data=Data()
            for try await byte in bytes {
                if data.count>=limit { throw large }
                data.append(byte)
            }
            return (data,url,mime)
        }
        throw MissingSourceText("Too many redirects. Save the final public address.")
    }
}

enum PageText {
    static func captions(_ data:Data,_ title:String) throws -> SourcePage {
        let text=String(decoding:data,as:UTF8.self).replacingOccurrences(of:"\r",with:"")
        var lines=[String](),cue=false
        for raw in text.components(separatedBy:"\n") {
            let s=raw.trimmingCharacters(in:.whitespaces)
            if s.isEmpty { cue=false;continue }
            if s.contains("-->"),s.contains(":") { cue=true;continue }
            if !cue { continue }
            let line=s.replacingOccurrences(of:"<[^>]{0,150}>",with:"",options:.regularExpression)
            if lines.last != line { lines.append(line) }
        }
        guard !lines.isEmpty else { throw MissingSourceText("Captions unavailable. Paste a transcript.") }
        return SourcePage(title,lines.joined(separator:"\n"),"Captions")
    }
    static func parse(_ data:Data,_ url:URL) throws -> (page:SourcePage,track:URL?) {
        let bad=MissingSourceText("No article text found. Open the original and add text or a screenshot.")
        let options = HTML_PARSE_RECOVER.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue | HTML_PARSE_NONET.rawValue
        guard !data.isEmpty, data.count<=PublicPage.htmlLimit(url),let doc=data.withUnsafeBytes({ raw in
            htmlReadMemory(raw.baseAddress?.assumingMemoryBound(to:CChar.self),Int32(raw.count),nil,"UTF-8",Int32(options))
        }) else { throw bad }
        defer { xmlFreeDoc(doc) }
        typealias Node=xmlNodePtr
        func prop(_ node:Node,_ key:String) -> String {
            guard let p=xmlGetProp(node,key) else { return "" }
            defer { xmlFree(p) }
            return String(cString:p)
        }
        var roots=[Int:Node](),head="",h1="",track:URL?,video=false,transcript="",challenge=false
        let skip:Set<String>=["script","style","nav","aside","header","footer","form","button","noscript","iframe","svg","template","canvas"]
        let block:Set<String>=["article","section","p","div","br","li","pre","blockquote","h1","h2","h3","h4","tr","td","dt","dd"]
        let host=url.host?.lowercased() ?? ""
        let wechat=host==WeChatPage.host
        var postKind:String?, statusText=""
        func walk(_ first:Node?,_ visit:(Node,String)->Bool) {
            var cur=first
            while let node=cur {
                cur=node.pointee.next
                let tag=String(cString:node.pointee.name).lowercased()
                if visit(node,tag) { walk(node.pointee.children,visit) }
            }
        }
        func content(_ node:Node) -> String {
            var out=""
            walk(node.pointee.children) { n,t in
                if t=="text",let c=n.pointee.content { out += String(cString:c) }
                if skip.contains(t) || t=="video" || t=="audio" { return false }
                if block.contains(t) { out += "\n" }
                return true
            }
            return out.split(separator:"\n").map { $0.split(whereSeparator:{$0.isWhitespace}).joined(separator:" ") }
                .filter { !$0.isEmpty }.joined(separator:"\n")
        }
        walk(xmlDocGetRootElement(doc)) { node,t in
            guard node.pointee.type==XML_ELEMENT_NODE else { return false }
            let id=prop(node,"id").lowercased()
            let classes=prop(node,"class").lowercased().split(separator:" ")
            if wechat {
                if id=="js_text_desc" { postKind="WeChat text post" }
                if id=="js_share_content_page_hd" { postKind="WeChat photo caption" }
                if classes.contains("weui-msg__title") { statusText=content(node) }
            }
            if t=="title" { head=content(node) }
            if t=="h1" || id=="activity-name" { if h1.isEmpty { h1=content(node) } }
            if t=="meta",prop(node,"property")=="og:title" { head=prop(node,"content") }
            if t=="video" { video=true }
            if t=="track",track==nil,["captions","subtitles"].contains(prop(node,"kind").lowercased()),
               !prop(node,"src").isEmpty { track=URL(string:prop(node,"src"),relativeTo:url)?.absoluteURL }
            if t=="script",prop(node,"type")=="application/ld+json",let c=node.pointee.children?.pointee.content,
               let obj=try? JSONSerialization.jsonObject(with:Data(String(cString:c).utf8)) as? [String:Any],
               obj["@type"] as? String == "VideoObject" { video=true; transcript=obj["transcript"] as? String ?? "" }
            if ["transcript","video-transcript"].contains(id) || prop(node,"itemprop")=="transcript" { transcript=content(node) }
            if id=="js_content" { roots[5]=node }
            else if ["post-content","article-body","entry-content","article-content"].contains(where:{classes.contains(Substring($0)) || id==$0}) || prop(node,"itemprop")=="articleBody" { roots[4]=node }
            else if t=="article" && roots[3]==nil { roots[3]=node }
            else if t=="main" || prop(node,"role")=="main" { roots[2]=node }
            else if t=="body" { roots[1]=node }
            if ["captcha","challenge-form","login-form","js_verify"].contains(id) { challenge=true }
            return !["style","script","svg","template"].contains(t)
        }
        let title=h1.isEmpty ? head : h1
        if wechat {
            if challenge || WeChatPage.isChallenge(url) { throw WeChatPage.verification }
            if !statusText.isEmpty || (roots[5]==nil && postKind==nil) {
                let status=statusText+" "+(roots[1].map { String(content($0).prefix(350)) } ?? "")
                _ = try WeChatPage.page(title:head,body:status,kind:"WeChat article")
                throw WeChatPage.missing
            }
            if let postKind {
                let body=try WeChatPage.postText(data)
                return (try WeChatPage.page(title:title,body:body,kind:postKind),nil)
            }
            guard let root=roots[5] else { throw WeChatPage.missing }
            return (try WeChatPage.page(title:title,body:content(root),kind:"WeChat article"),nil)
        }
        let blocked=["环境异常","访问过于频繁","内容已被删除","验证后继续","just a moment","sign in to continue","access denied","security verification","verify you are human","captcha","登录后查看","该内容无法查看"]
        if challenge || blocked.contains(where:{head.lowercased().contains($0)}) {
            throw MissingSourceText("Site requires access or verification. Paste the article instead.")
        }
        let videoHosts=["youtube.com","youtu.be","bilibili.com","b23.tv","vimeo.com","douyin.com","tiktok.com"]
        if track != nil { return (SourcePage(title,"","Captions"),track) }
        if !transcript.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { return (SourcePage(title,transcript,"Transcript"),nil) }
        if videoHosts.contains(where:{ host==$0 || host.hasSuffix("."+$0) }) || (video && roots[3]==nil && roots[4]==nil) {
            throw MissingSourceText("No public transcript found. Paste captions or a transcript.")
        }
        guard let priority=roots.keys.max(),let node=roots[priority] else { throw bad }
        let body=content(node)
        guard body.count>=20,body != title,!blocked.contains(where:{body.prefix(350).lowercased().contains($0)}),
              priority>1 || (body.count>180 && body.contains("\n")) else { throw bad }
        return (SourcePage(title,body,"Article"),nil)
    }
}
