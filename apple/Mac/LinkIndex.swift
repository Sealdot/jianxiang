import Foundation

// Validate each redirect before it is requested. No browser session or page scripts.
final class StopRedirects: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

// Retain the pre-3.2.4 WeChat keys and file names. Derived data is local and
// never replaces a committed link, a note or a manual classification.
struct IndexedLink {
  enum Source: String {
    case wechat, douyin
  }
  let source: Source
  let partID: String?
  let url: URL
  let file: URL

  struct Entry: Codable {
    let url: URL
    var article: WeChatArticle?
    var video: DouyinVideo?
    var issue: String?

    var title: String? { article?.title ?? video?.sections.title }
  }

  static func links(_ store: LocalStore, _ record: LocalRecord, parts: [ItemPart]? = nil) -> [Self] {
    func link(_ value: String?, _ id: String?) -> Self? {
      guard let value, let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
        id.map({ UUID(uuidString: $0) != nil }) ?? true else { return nil }
      let source: Source
      if WeChatPage.identity(url) != nil { source = .wechat }
      else if DouyinPage.target(url) != nil { source = .douyin }
      else { return nil }
      return Self(source: source, partID: id, url: url,
                  file: store.file(record, ".\(source.rawValue)-\(id ?? "link").json"))
    }
    if record.kind == "item" {
      let manifest = parts ?? (try? store.itemManifest(record)) ?? []
      return manifest.sorted { $0.position < $1.position }.compactMap {
        $0.kind == "link" ? link($0.url, $0.id) : nil
      }
    }
    return [link(record.url, nil)].compactMap { $0 }
  }

  var entry: Entry? {
    guard let bytes = try? Data(contentsOf: file),
      let cached = try? JSONDecoder().decode(Entry.self, from: bytes), cached.url == url,
      cached.issue != nil || cached.title != nil
    else { return nil }
    return cached
  }

  var loading: String { source == .douyin ? jxText("Reading Douyin details…") : jxText("Reading WeChat article…") }

  func label(_ cached: Entry?) -> String {
    if source == .wechat { return jxText("WeChat article") }
    return cached?.video == nil ? jxText("Douyin link") : jxText("Douyin video")
  }

  func title(_ original: String, _ cached: Entry?, _ record: LocalRecord, _ parts: [ItemPart])
    -> String
  {
    guard (record.url ?? parts.sorted { $0.position < $1.position }.compactMap(\.url).first)
        == url.absoluteString,
      ([record.text] + parts.map(\.text)).compactMap({ $0 }).allSatisfy({
        $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      }),
      original.isEmpty || url.absoluteString.hasPrefix(original)
        || (original.hasSuffix("…") && url.absoluteString.hasPrefix(original.dropLast()))
        || (source == .wechat && original.hasPrefix("https://mp.weixin.qq.com/"))
    else { return original }
    return cached?.title ?? (source == .wechat ? jxText("WeChat article") : jxText("Douyin link"))
  }

  func caption(_ cached: Entry?) -> String {
    if let video = cached?.video {
      let text = video.caption
      return text.isEmpty ? jxText("Douyin video") : text
    }
    return cached?.article?.caption ?? cached?.issue.map { jxText($0) } ?? jxText("Link saved on this Mac")
  }

  static func fetch(_ link: Self) async throws -> Entry {
    switch link.source {
    case .wechat: return try await Entry(url: link.url, article: WeChatPage.fetch(link.url))
    case .douyin: return try await Entry(url: link.url, video: DouyinPage.fetch(link.url))
    }
  }
}

actor LinkIndex {
  static let shared = LinkIndex()
  static let changed = Notification.Name("JXLinkChanged")
  private var active = Set<URL>()

  func index(_ store: LocalStore, record: LocalRecord) async {
    for link in IndexedLink.links(store, record) {
      guard !Task.isCancelled else { return }
      if link.entry == nil { await load(link) }
    }
  }

  func load(_ link: IndexedLink,
            fetch: (IndexedLink) async throws -> IndexedLink.Entry = IndexedLink.fetch) async {
    guard link.entry?.title == nil, active.insert(link.file).inserted else { return }
    defer { active.remove(link.file) }
    let result: IndexedLink.Entry
    do {
      result = try await fetch(link)
    } catch {
      guard !Task.isCancelled else { return }
      let fallback = link.source == .douyin ? DouyinIssue.network.rawValue : WeChatIssue.network.rawValue
      result = .init(url: link.url, issue: (error as? DouyinIssue)?.rawValue
        ?? (error as? WeChatIssue)?.rawValue ?? fallback)
    }
    guard !Task.isCancelled else { return }
    let failure: String?
    do {
      try JSONEncoder().encode(result).write(to: link.file, options: .atomic)
      failure = nil
    } catch { failure = WeChatIssue.storage.rawValue }
    await MainActor.run {
      NotificationCenter.default.post(name: Self.changed, object: link.file,
                                      userInfo: failure.map { ["error": $0] })
      NotificationCenter.default.post(name: Notification.Name("JXTimelineRefresh"), object: nil)
    }
  }
}
