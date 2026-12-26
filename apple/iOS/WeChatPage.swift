import Foundation


enum WeChatPage {
    static let host = "mp.weixin.qq.com"
    static let verification = MissingSourceText("WeChat needs verification. Open the article here or add a screenshot.", .verification)
    static let unavailable = MissingSourceText("WeChat says this article is unavailable. Add a saved copy if you have one.", .unavailable)
    static let missing = MissingSourceText("No article text found. Open the article here or add a screenshot.", .noText)

    static func trusted(_ url: URL) -> Bool {
        PublicPage.acceptable(url) && url.host?.lowercased() == host
    }
    // A scene/tracking parameter can change during a challenge. Never match just
    // the domain, a title, or one component of a long-form article address.
    static func identity(_ url: URL) -> String? {
        guard trusted(url), let parts = URLComponents(url:url,resolvingAgainstBaseURL:false) else { return nil }
        let path = parts.percentEncodedPath
        if path.range(of:#"^/s/[A-Za-z0-9_-]+/?$"#, options:.regularExpression) != nil {
            return String(path.dropFirst(3)).trimmingCharacters(in:CharacterSet(charactersIn:"/"))
        }
        guard path == "/s" || path == "/s/" else { return nil }
        let items = parts.queryItems ?? []
        var fields = [String]()
        for name in ["__biz","mid","idx","sn"] {
            let values = items.filter { $0.name == name }
            guard values.count == 1, let value = values.first?.value, !value.isEmpty,
                  value.range(of:#"^[A-Za-z0-9_+/=-]+$"#,options:.regularExpression) != nil else { return nil }
            fields.append(value)
        }
        return fields.joined(separator:":")
    }
    static func matches(_ url:URL, original:URL) -> Bool {
        guard let wanted=identity(original) else { return false }
        return wanted == identity(url)
    }
    static func isChallenge(_ url:URL) -> Bool {
        trusted(url) && ["/mp/wappoc_appmsgcaptcha","/mp/verify","/mp/appmsgcaptcha"].contains(url.path)
    }
    static func page(title:String, body:String, kind:String) throws -> SourcePage {
        let name=title.trimmingCharacters(in:.whitespacesAndNewlines)
        let value=body.trimmingCharacters(in:.whitespacesAndNewlines)
        let sample=name + "\n" + value.prefix(350)
        if ["该内容已被发布者删除","该内容暂时无法查看","内容已被删除","此内容已被删除","该内容无法查看"].contains(where:sample.contains) {
            throw unavailable
        }
        if ["环境异常","完成验证后","访问过于频繁","验证后继续","登录后查看","security verification","captcha"].contains(where:sample.lowercased().contains) {
            throw verification
        }
        guard value.count >= (kind == "WeChat article" ? 20 : 4), value != name,
              value.unicodeScalars.contains(where:CharacterSet.alphanumerics.contains) else { throw missing }
        return SourcePage(name,value,kind)
    }

    // Inspect the literal only for known text and photo layouts. No script is
    // evaluated. Ignore empty duplicates and reject conflicting candidates.
    static func postText(_ data:Data) throws -> String {
        let html=String(decoding:data,as:UTF8.self) as NSString
        let field = try NSRegularExpression(pattern:#"\bcontent_noencode\s*:\s*JsDecode\s*\(\s*'"#)
        var search=NSRange(location:0,length:html.length)
        var result:String?
        var attempts=0
        while let match=field.firstMatch(in:html as String,range:search) {
            attempts+=1
            guard attempts<=12 else { throw missing }
            let start=NSMaxRange(match.range)
            let end=min(start+600_000,html.length)
            var i=start
            while i<end && html.character(at:i) != 39 {
                if html.character(at:i)==92 { i+=1 }
                i+=1
            }
            guard i<end else { throw missing }
            let raw=html.substring(with:NSRange(location:start,length:i-start))
            let value=try literal(raw).trimmingCharacters(in:.whitespacesAndNewlines)
            if !value.isEmpty {
                guard result == nil || value == result else { throw missing }
                result=value
            }
            search=NSRange(location:i+1,length:html.length-i-1)
        }
        guard let result else { throw missing }
        return result
    }
    private static func literal(_ raw:String) throws -> String {
        // Convert JS-only escapes to JSON so UTF-16 surrogate pairs decode safely.
        var json:[UInt8]=[34]
        var bytes=raw.utf8.makeIterator()
        while let c=bytes.next() {
            if c==92 {
                guard let esc=bytes.next() else { throw missing }
                switch esc {
                case 120: json += [92,117,48,48]
                case 39: json.append(39)
                default: json += [92,esc]
                }
            } else {
                if c==34 { json.append(92) }
                json.append(c)
            }
        }
        json.append(34)
        guard var value=try? JSONDecoder().decode(String.self,from:Data(json)) else { throw missing }
        for (from,to) in [("&nbsp;"," "),("&lt;","<"),("&gt;",">"),("&quot;","\""),("&#39;","'"),("&amp;","&")] {
            value=value.replacingOccurrences(of:from,with:to)
        }
        return value
    }
}
