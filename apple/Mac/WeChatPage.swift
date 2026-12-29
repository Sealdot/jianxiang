import Foundation
import libxml2

struct WeChatArticle: Codable {
  let title: String
  let account: String
  let body: String

  var caption: String {
    [account, String(body.prefix(120)).replacingOccurrences(of: "\n", with: " ")]
      .filter { !$0.isEmpty }.joined(separator: " · ")
  }
}

enum WeChatIssue: String, Error, Codable {
  case verification = "WeChat needs verification. Open the live page to continue."
  case unavailable = "This article was removed or is unavailable."
  case missing = "Couldn’t read the article. Open the live page or retry."
  case network = "Can’t reach WeChat. Try again later."
  case tooLarge = "This page is too large. Open the live page."
  case storage = "Couldn’t save the result. Check available disk space."
}

enum WeChatPage {
  static let limit = 6_000_000
  static let host = "mp.weixin.qq.com"
  static let missing = WeChatIssue.missing
  static let unavailable = WeChatIssue.unavailable
  static let verification = WeChatIssue.verification

  static func trusted(_ url: URL) -> Bool {
    url.scheme?.lowercased() == "https" && url.host?.lowercased() == host && url.user == nil
      && url.password == nil && (url.port == nil || url.port == 443)
  }
  // A scene/tracking parameter can change during a challenge. Never match just
  // the domain, a title, or one component of a long-form article address.
  static func identity(_ url: URL) -> String? {
    guard trusted(url), let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return nil
    }
    let path = parts.percentEncodedPath
    if path.range(of: #"^/s/[A-Za-z0-9_-]+/?$"#, options: .regularExpression) != nil {
      return String(path.dropFirst(3)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
    guard path == "/s" || path == "/s/" else { return nil }
    let items = parts.queryItems ?? []
    var fields = [String]()
    for name in ["__biz", "mid", "idx", "sn"] {
      let values = items.filter { $0.name == name }
      guard values.count == 1, let value = values.first?.value, !value.isEmpty,
        value.range(of: #"^[A-Za-z0-9_+/=-]+$"#, options: .regularExpression) != nil
      else { return nil }
      fields.append(value)
    }
    return fields.joined(separator: ":")
  }
  static func matches(_ url: URL, original: URL) -> Bool {
    guard let wanted = identity(original) else { return false }
    return wanted == identity(url)
  }
  static func isChallenge(_ url: URL) -> Bool {
    trusted(url)
      && ["/mp/wappoc_appmsgcaptcha", "/mp/verify", "/mp/appmsgcaptcha"].contains(url.path)
  }

  static func fetch(_ original: URL) async throws -> WeChatArticle {
    guard identity(original) != nil else { throw missing }
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.timeoutIntervalForResource = 25
    let client = URLSession(configuration: config, delegate: StopRedirects(), delegateQueue: nil)
    defer { client.invalidateAndCancel() }
    var url = original
    for _ in 0..<4 {
      try Task.checkCancellation()
      var request = URLRequest(url: url, timeoutInterval: 14)
      request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
      // The default CFNetwork client can receive a verification interstitial instead of HTML.
      request.setValue(
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
        forHTTPHeaderField: "User-Agent")
      let (bytes, response) = try await client.bytes(for: request)
      defer { bytes.task.cancel() }
      guard let http = response as? HTTPURLResponse else { throw WeChatIssue.network }
      if (300...399).contains(http.statusCode),
        let value = http.value(forHTTPHeaderField: "Location"),
        let next = URL(string: value, relativeTo: url)?.absoluteURL
      {
        if isChallenge(next) { throw verification }
        guard matches(next, original: original) else { throw missing }
        url = next
        continue
      }
      guard http.statusCode == 200, let final = http.url, matches(final, original: original),
        ["text/html", "application/xhtml+xml"].contains(http.mimeType ?? "")
      else { throw missing }
      guard response.expectedContentLength <= limit else { throw WeChatIssue.tooLarge }
      var data = Data()
      for try await byte in bytes {
        guard data.count < limit else { throw WeChatIssue.tooLarge }
        data.append(byte)
      }
      return try parse(data)
    }
    throw missing
  }

  static func parse(_ data: Data) throws -> WeChatArticle {
    guard data.count <= limit else { throw WeChatIssue.tooLarge }
    let options =
      HTML_PARSE_RECOVER.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue
      | HTML_PARSE_NONET.rawValue
    guard !data.isEmpty,
      let doc = data.withUnsafeBytes({ raw in
        htmlReadMemory(
          raw.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(raw.count), nil, "UTF-8",
          Int32(options))
      })
    else { throw missing }
    defer { xmlFreeDoc(doc) }
    typealias Node = xmlNodePtr
    func prop(_ node: Node, _ key: String) -> String {
      guard let p = xmlGetProp(node, key) else { return "" }
      defer { xmlFree(p) }
      return String(cString: p)
    }
    let skip: Set<String> = [
      "script", "style", "nav", "aside", "header", "footer", "form", "button", "noscript", "iframe",
      "svg", "template", "canvas",
    ]
    let block: Set<String> = [
      "article", "section", "p", "div", "br", "li", "pre", "blockquote", "h1", "h2", "h3", "h4",
      "tr", "td", "dt", "dd",
    ]
    func walk(_ first: Node?, _ visit: (Node, String) -> Bool) {
      var cur = first
      while let node = cur {
        cur = node.pointee.next
        let tag = String(cString: node.pointee.name).lowercased()
        if visit(node, tag) { walk(node.pointee.children, visit) }
      }
    }
    func content(_ node: Node) -> String {
      var out = ""
      walk(node.pointee.children) { n, t in
        if t == "text", let c = n.pointee.content { out += String(cString: c) }
        if skip.contains(t) || t == "video" || t == "audio" { return false }
        if block.contains(t) { out += "\n" }
        return true
      }
      return out.split(separator: "\n").map {
        $0.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
      }
      .filter { !$0.isEmpty }.joined(separator: "\n")
    }
    var root: Node?
    var bodyNode: Node?
    var heading = ""
    var pageTitle = ""
    var metaTitle = ""
    var account = ""
    var status = ""
    var challenge = false
    var post = false
    walk(xmlDocGetRootElement(doc)) { node, tag in
      guard node.pointee.type == XML_ELEMENT_NODE else { return false }
      let id = prop(node, "id")
      switch id {
      case "js_content": root = node
      case "js_name": account = content(node)
      case "activity-name", "js_text_title": heading = content(node)
      case "js_text_desc", "js_share_content_page_hd": post = true
      case "js_verify", "captcha", "challenge-form", "login-form": challenge = true
      default: break
      }
      if tag == "body" { bodyNode = node }
      if tag == "title" { pageTitle = content(node) }
      if tag == "meta", prop(node, "property") == "og:title" { metaTitle = prop(node, "content") }
      if prop(node, "class").split(separator: " ").contains("weui-msg__title") {
        status = content(node)
      }
      return !["style", "script", "svg", "template"].contains(tag)
    }
    if challenge { throw verification }
    let name =
      [heading, metaTitle, pageTitle].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first { !$0.isEmpty && $0 != "微信公众平台" } ?? ""
    let text: String
    if !status.isEmpty || (root == nil && !post) {
      let sample = status + (bodyNode.map { String(content($0).prefix(350)) } ?? "")
      try checkStatus(name + sample)
      throw missing
    } else if post {
      text = try postText(data)
    } else if let root {
      text = content(root)
    } else {
      throw missing
    }
    try checkStatus(name + "\n" + text.prefix(350))
    // A signed article container or known post can contain a useful one-line note.
    // Reject access notices separately, before deciding whether text is usable.
    guard !text.isEmpty, post || text != name,
      text.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains)
    else { throw missing }
    return WeChatArticle(
      title: String((name.isEmpty ? text : name).prefix(200)),
      account: String(account.prefix(100)), body: text)
  }

  private static func checkStatus(_ sample: String) throws {
    if ["该内容已被发布者删除", "该内容暂时无法查看", "内容已被删除", "此内容已被删除", "该内容无法查看"].contains(where: sample.contains)
    {
      throw unavailable
    }
    if ["环境异常", "完成验证后", "访问过于频繁", "验证后继续", "登录后查看", "请先登录", "登录后继续", "sign in to continue", "log in to view", "security verification", "captcha"].contains(
      where: sample.lowercased().contains)
    {
      throw verification
    }
  }
  // Inspect the literal only for known text and photo layouts. No script is
  // evaluated. Ignore empty duplicates and reject conflicting candidates.
  static func postText(_ data: Data) throws -> String {
    let html = String(decoding: data, as: UTF8.self) as NSString
    let field = try NSRegularExpression(pattern: #"\bcontent_noencode\s*:\s*JsDecode\s*\(\s*'"#)
    var search = NSRange(location: 0, length: html.length)
    var result: String?
    var attempts = 0
    while let match = field.firstMatch(in: html as String, range: search) {
      attempts += 1
      guard attempts <= 12 else { throw missing }
      let start = NSMaxRange(match.range)
      let end = min(start + 600_000, html.length)
      var i = start
      while i < end && html.character(at: i) != 39 {
        if html.character(at: i) == 92 { i += 1 }
        i += 1
      }
      guard i < end else { throw missing }
      let raw = html.substring(with: NSRange(location: start, length: i - start))
      let value = try literal(raw).trimmingCharacters(in: .whitespacesAndNewlines)
      if !value.isEmpty {
        guard result == nil || value == result else { throw missing }
        result = value
      }
      search = NSRange(location: i + 1, length: html.length - i - 1)
    }
    guard let result else { throw missing }
    return result
  }
  private static func literal(_ raw: String) throws -> String {
    // Convert JS-only escapes to JSON so UTF-16 surrogate pairs decode safely.
    var json: [UInt8] = [34]
    var bytes = raw.utf8.makeIterator()
    while let c = bytes.next() {
      if c == 92 {
        guard let esc = bytes.next() else { throw missing }
        switch esc {
        case 120: json += [92, 117, 48, 48]
        case 39: json.append(39)
        default: json += [92, esc]
        }
      } else {
        if c == 34 { json.append(92) }
        json.append(c)
      }
    }
    json.append(34)
    guard var value = try? JSONDecoder().decode(String.self, from: Data(json)) else {
      throw missing
    }
    for (from, to) in [
      ("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"),
      ("&amp;", "&"),
    ] {
      value = value.replacingOccurrences(of: from, with: to)
    }
    return value
  }
}
