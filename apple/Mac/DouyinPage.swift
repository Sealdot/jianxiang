import Foundation

// Keep only public, searchable fields. In particular, never persist the page's
// session data, temporary video addresses or recommendations.
struct DouyinVideo: Codable {
  let id: String
  let description: String
  let author: String
  let durationMS: Int?
  let published: Date?

  var duration: String? {
    guard let ms = durationMS, ms > 0 else { return nil }
    let seconds = max(1, Int((Double(ms) / 1000).rounded()))
    if seconds >= 3600 {
      return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
  }

  // The share description often joins a headline with the same sentence and
  // hashtags. Shorten the display only. Search keeps the unabridged original.
  var sections: (title: String, body: String) {
    let trim = CharacterSet.whitespacesAndNewlines
    let lead = description.prefix { !$0.isNewline }
    let cut = lead.range(of: #"\s+#"#, options: .regularExpression)?.lowerBound ?? lead.endIndex
    let headline = String(lead[..<cut])
    guard headline.count <= 80 else {
      return (String(headline.prefix(39)) + "…", description)
    }
    let title = headline.replacingOccurrences(of: #"(.{8,})\s+\1$"#, with: "$1", options: .regularExpression)
    let body = String(description[cut...]).trimmingCharacters(in: trim)
    return (title, body)
  }

  var caption: String {
    let body = String(sections.body.prefix(120)).replacingOccurrences(of: "\n", with: " ")
    return [author.isEmpty ? nil : author, duration, body.isEmpty ? nil : body]
      .compactMap { $0 }.joined(separator: " · ")
  }
}

enum DouyinIssue: String, Error {
  case missing = "No video details found. Open the link or retry."
  case unavailable = "No video is available at this address. Open the original link to check."
  case network = "Can’t reach Douyin. Try again later."
  case tooLarge = "This Douyin page is too large. Open the original link."
}

enum DouyinPage {
  static let limit = 3_000_000

  enum Target: Equatable {
    case short(String)
    case video(String)

    var url: URL {
      switch self {
      case .short(let code): return URL(string: "https://v.douyin.com/\(code)/")!
      case .video(let id): return URL(string: "https://www.iesdouyin.com/share/video/\(id)/")!
      }
    }
  }

  // Reconstruct requests from validated components only. Neither a pasted
  // tracking query nor an arbitrary Location header becomes a network request.
  static func target(_ url: URL) -> Target? {
    guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
      url.port == nil || url.port == 443,
      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return nil }
    let path = parts.percentEncodedPath
    switch parts.host?.lowercased() {
    case "v.douyin.com":
      guard path.range(of: #"^/[A-Za-z0-9_-]{1,80}/?$"#, options: .regularExpression) != nil
      else { return nil }
      return .short(url.lastPathComponent)
    case "www.douyin.com", "douyin.com", "m.douyin.com", "www.iesdouyin.com", "iesdouyin.com":
      if path.range(of: #"^/(share/)?video/[0-9]{10,20}/?$"#, options: .regularExpression) != nil {
        return .video(url.lastPathComponent)
      }
      let ids = (parts.queryItems ?? []).filter { $0.name == "modal_id" }
      if parts.host?.lowercased() == "www.douyin.com", ids.count == 1, let id = ids[0].value,
        id.range(of: #"^[0-9]{10,20}\z"#, options: .regularExpression) != nil
      { return .video(id) }
      return nil
    default: return nil
    }
  }

  static func fetch(_ original: URL) async throws -> DouyinVideo {
    guard var destination = target(original) else { throw DouyinIssue.missing }
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.timeoutIntervalForResource = 20
    let client = URLSession(configuration: config, delegate: StopRedirects(), delegateQueue: nil)
    defer { client.invalidateAndCancel() }
    for _ in 0..<2 {
      try Task.checkCancellation()
      var request = URLRequest(url: destination.url, timeoutInterval: 12)
      request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
      request.setValue(
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1",
        forHTTPHeaderField: "User-Agent")
      let (bytes, response) = try await client.bytes(for: request)
      defer { bytes.task.cancel() }
      guard let http = response as? HTTPURLResponse, http.url == destination.url
      else { throw DouyinIssue.network }
      if case .short = destination {
        guard (300...399).contains(http.statusCode),
          let value = http.value(forHTTPHeaderField: "Location"), let url = URL(string: value),
          case .video(let id) = target(url) else { throw DouyinIssue.unavailable }
        destination = .video(id)
        continue
      }
      guard case .video(let id) = destination, http.statusCode == 200,
        ["text/html", "application/xhtml+xml"].contains(http.mimeType ?? "")
      else { throw DouyinIssue.missing }
      guard response.expectedContentLength <= limit else { throw DouyinIssue.tooLarge }
      var data = Data()
      for try await byte in bytes {
        guard data.count < limit else { throw DouyinIssue.tooLarge }
        data.append(byte)
      }
      return try parse(data, id: id)
    }
    throw DouyinIssue.missing
  }

  // Read the server-rendered JSON for this item only. Do not run scripts or
  // infer the video from a login page's <title> or a neighboring recommendation.
  static func parse(_ data: Data, id: String) throws -> DouyinVideo {
    guard data.count <= limit else { throw DouyinIssue.tooLarge }
    typealias Object = [String: Any]
    guard let html = String(data: data, encoding: .utf8),
      let start = html.range(of: #"<script\b[^>]*>\s*window\._ROUTER_DATA\s*=\s*"#,
                             options: .regularExpression)?.upperBound,
      let end = html[start...].range(of: "</script>")?.lowerBound,
      let json = html[start..<end].trimmingCharacters(in: .whitespacesAndNewlines.union(
        CharacterSet(charactersIn: ";"))).data(using: .utf8),
      let router = try? JSONSerialization.jsonObject(with: json) as? Object,
      let loaders = router["loaderData"] as? Object, let page = loaders["video_(id)/page"] as? Object,
      page["itemId"] == nil || page["itemId"] as? String == id,
      let info = page["videoInfoRes"] as? Object
    else { throw DouyinIssue.missing }
    guard (info["status_code"] as? Int ?? 0) == 0, let items = info["item_list"] as? [Object],
      let item = items.first(where: { $0["aweme_id"] as? String == id }),
      let video = item["video"] as? Object, (item["images"] as? [Any] ?? []).isEmpty
    else { throw DouyinIssue.unavailable }
    let trim = CharacterSet.whitespacesAndNewlines
    guard let text = (item["desc"] as? String)?.trimmingCharacters(in: trim), !text.isEmpty
    else { throw DouyinIssue.missing }
    let author = (item["author"] as? Object)?["nickname"] as? String ?? ""
    let stamp = item["create_time"] as? TimeInterval
    return DouyinVideo(id: id, description: text, author: author.trimmingCharacters(in: trim),
                        durationMS: video["duration"] as? Int,
                        published: stamp.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil })
  }
}
