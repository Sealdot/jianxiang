import Foundation
import CryptoKit

// Mirrors only the signed-in reader's personal data. Nothing here is a LocalRecord
// or an input to device sync, KnowledgeVault, analytics, or model processing.
typealias WRObject = [String: Any]
private func str(_ x: Any?) -> String {
    ((x as? String) ?? (x as? NSNumber)?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
}
private func num(_ x: Any?) -> Int { Int(str(x)) ?? 0 }
private func flag(_ x: Any?) -> Bool { num(x) == 1 || str(x) == "true" }
private func seconds(_ x: Any?) -> Int { let n = num(x); return n > 10_000_000_000 ? n / 1000 : n }

struct WRNote: Identifiable, Codable, Equatable {
    let id: String
    let thought: Bool
    var content: String
    var quote: String
    var chapter: String
    var created: Int
    func matches(_ text: String) -> Bool {
        text.isEmpty || [content,quote,chapter].contains { $0.localizedCaseInsensitiveContains(text) }
    }
}
struct WRBook: Identifiable, Codable, Equatable {
    let id: String
    var title = "", author = ""
    var years = Set<Int>()
    var finished = false, tracked = false
    var lastRead = 0, sort = 0, lines = 0, thoughts = 0
    var notes = [String:WRNote]()
    var fetched = ""
    var remote: Int { lines + thoughts }
    var revision: String { "\(sort)/\(lines)/\(thoughts)" }
    var display: String { title.isEmpty ? "Title pending · \(id.suffix(6))" : title }
    var state: String { finished ? "Finished" : !years.isEmpty || lastRead > 0 ? "Read" : "In library" }
    var timestamp: Int { max(lastRead,sort,notes.values.map(\.created).max() ?? 0) }
    var yearLabel: String { years.sorted().map(String.init).joined(separator: ", ") }
    mutating func enrich(_ info: WRObject) {
        if !str(info["title"]).isEmpty { title = str(info["title"]) }
        if !str(info["author"]).isEmpty { author = str(info["author"]) }
        finished = finished || flag(info["finishReading"])
        lastRead = max(lastRead, seconds(info["readUpdateTime"]))
    }
    // The first hit should point to the same passage in search and in the book.
    func matchingNotes(_ term: String) -> [WRNote] {
        notes.values.filter { $0.matches(term) }.sorted {
            $0.created == $1.created ? $0.id < $1.id : $0.created > $1.created
        }
    }
    func matches(_ term: String) -> Bool {
        term.isEmpty || title.localizedCaseInsensitiveContains(term) || author.localizedCaseInsensitiveContains(term)
            || notes.values.contains { $0.matches(term) }
    }
}
struct WRLibrary: Codable {
    var account = ""
    var connected = false, automatic = true, bulk = false
    var checkedYears = [String:Int]()
    var books = [String:WRBook]()
    var lastSync = 0
    var lastCheck = 0
    var interrupted: Bool?
    // Missing in older libraries. Keep the user's hourly preference while waiting.
    var needsKeychainApproval: Bool?
    var canAutoSync: Bool { connected && automatic && needsKeychainApproval != true }
    var repairedInitialSync: Bool?
    var error = ""
    var stats: WRStats {
        var s = WRStats()
        for b in books.values {
            s.books += 1
            if b.title.isEmpty { s.unknown += 1 }
            if b.finished { s.finished += 1 }
            if b.remote > 0 && !b.tracked && !bulk && b.notes.isEmpty { s.waiting += 1 }
            for n in b.notes.values {
                if n.thought { s.thoughts += 1 } else { s.lines += 1 }
            }
        }
        return s
    }
    func ordered(_ query: String) -> [WRBook] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return books.values.filter { $0.matches(text) }.map { ($0,$0.timestamp,$0.years.max() ?? 0) }
            .sorted { a,b in
                if a.2 != b.2 { return a.2 > b.2 }
                return a.1 == b.1 ? a.0.display.localizedStandardCompare(b.0.display) == .orderedAscending : a.1 > b.1
            }.map { $0.0 }
    }
}
struct WRStats: Codable {
    var books = 0, finished = 0, lines = 0, thoughts = 0, waiting = 0, unknown = 0
}

enum WRFailure: Error, Equatable {
    case auth, account, blocked, gateway, remote(Int), partial(String), format(String), upgrade, storage, secret, file, network, busy
    var message: String {
        switch self {
        case .auth: return "Authorization failed. Update your WeRead key in Settings."
        case .account: return "Use the original account or remove its local reading data before switching accounts."
        case .blocked: return "WeRead has limited requests. Progress saved. Try again later."
        case .remote(let code): return "WeRead error \(code). Try again later."
        case .partial(let details): return details
        case .gateway: return "WeRead did not return this data. Check authorization or try again later."
        case .format(let step): return "Incomplete \(step). Your data is intact. Try again later."
        case .upgrade: return "WeRead requires a newer client. Update Jianxiang and try again."
        case .storage: return "Check permissions and available space for the reading library."
        case .secret: return "Keychain is unavailable. Unlock this Mac and reconnect."
        case .file: return "Choose a complete JSON or JSONL notes export from weread-cli."
        case .network: return "Connection lost. Progress saved. Reconnect to resume."
        case .busy: return "Sync in progress. Try again later."
        }
    }
    var isRequestFailure: Bool {
        switch self {
        case .gateway, .remote, .format: return true
        default: return false
        }
    }
    var codeSuffix: String {
        if case .remote(let code) = self { return " (error \(code))" }
        return ""
    }
}
protocol WRFetching {
    func call(_ name: String, _ arguments: WRObject) async throws -> WRObject
}
private final class WRNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
final class WRGateway: WRFetching {
    private let token: String
    private let session: URLSession
    init(_ token: String) {
        self.token = token
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 90
        session = URLSession(configuration: config, delegate: WRNoRedirects(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
    static func decode(_ data: Data, status: Int) throws -> WRObject {
        if status == 401 || status == 403 { throw WRFailure.auth }
        if status == 429 { throw WRFailure.blocked }
        guard (200..<300).contains(status) else { throw WRFailure.remote(status) }
        guard data.count <= 32 * 1024 * 1024,
              var json = try? JSONSerialization.jsonObject(with: data) as? WRObject else { throw WRFailure.gateway }
        if !["","0"].contains(str(json["errcode"])) {
            let message = str(json["errmsg"]).lowercased()
            if ["401","403"].contains(str(json["errcode"])) || ["api key","apikey","密钥","授权","token"].contains(where: message.contains) {
                throw WRFailure.auth
            }
            if num(json["errcode"]) == 429 || message.contains("频繁") { throw WRFailure.blocked }
            if let code = Int(str(json["errcode"])), (-99999999...99999999).contains(code) {
                throw WRFailure.remote(code)
            }
            throw WRFailure.gateway
        }
        if json.removeValue(forKey: "upgrade_info") != nil && Set(json.keys).subtracting(["errcode","errmsg"]).isEmpty {
            throw WRFailure.upgrade
        }
        return json
    }
    func call(_ name: String, _ arguments: WRObject) async throws -> WRObject {
        try await Task.sleep(nanoseconds: 380_000_000)
        var body = arguments
        body["api_name"] = name
        body["skill_version"] = "1.0.7"
        var request = URLRequest(url: URL(string:"https://i.weread.qq.com/api/agent/gateway")!)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField:"Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data,response) = try await session.data(for:request)
        try Task.checkCancellation()
        return try Self.decode(data, status:(response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

// One writer per run. A page never advances its cursor without complete data.
// A book's note revision is committed only after both endpoints have finished.
final class WRSync {
    let api: WRFetching
    var library: WRLibrary
    let report: (String) -> Void
    let checkpoint: (WRLibrary) async throws -> Void
    let current: Int
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    init(_ api: WRFetching, _ library: WRLibrary, now: Date = Date(),
         report: @escaping (String) -> Void = { _ in },
         checkpoint: @escaping (WRLibrary) async throws -> Void = { _ in }) {
        self.api = api
        self.library = library
        self.current = Int(now.timeIntervalSince1970)
        self.report = report
        self.checkpoint = checkpoint
    }
    func authenticate() async throws {
        report("Checking your WeRead account…")
        let user = try await api.call("/user",[:])
        let id = str(user["userVid"])
        guard !id.isEmpty, id != "0" else { throw WRFailure.format("account details") }
        let account = SHA256.hash(data:Data(("weread:" + id).utf8)).map { String(format:"%02x",$0) }.joined()
        guard library.account.isEmpty || library.account == account else { throw WRFailure.account }
        library.account = account
    }
    func run(only: String? = nil, refresh: Bool = false) async throws {
        if let id = only {
            guard var book = library.books[id] else { throw WRFailure.format("book list") }
            report("Syncing highlights and thoughts…")
            try await notes(&book)
            book.tracked = true
            library.books[id] = book
            return
        }
        report("Checking your reading history…")
        let overall = try await api.call("/readdata/detail", ["mode":"overall","baseTime":0])
        let year = calendar.component(.year,from:Date(timeIntervalSince1970:TimeInterval(current)))
        func yearOf(_ stamp: Int) -> Int { calendar.component(.year,from:Date(timeIntervalSince1970:TimeInterval(stamp))) }
        let buckets = overall["readTimes"] as? WRObject ?? [:]
        var counts = [Int:Int]()
        for (key,value) in buckets {
            let y = yearOf(seconds(key))
            if (2015...year).contains(y) { counts[y] = num(value) }
        }
        let registration = yearOf(seconds(overall["registTime"]))
        guard !counts.isEmpty || registration >= 2015 || overall["shareInfo"] != nil || overall["totalReadTime"] != nil
        else { throw WRFailure.format("annual statistics") }
        let registeredYear = (2015...year).contains(registration) ? registration : nil
        let firstBucket = counts.keys.min()
        let start = min(registeredYear ?? firstBucket ?? 2015, firstBucket ?? year)
        var issues = [String]()
        try mergeHistory(overall,year:nil)
        var shelf = [String:WRObject]()
        let listing = try await api.call("/shelf/sync",[:])
        guard let items = listing["books"] as? [WRObject] else { throw WRFailure.format("bookshelf") }
        for item in items {
            let id = str(item["bookId"])
            guard !id.isEmpty else { continue }
            shelf[id] = item
            if flag(item["finishReading"]) || library.books[id] != nil {
                library.books[id,default:WRBook(id:id)].enrich(item)
            }
        }
        for y in (start...year).reversed() {
            let checked = library.checkedYears[String(y)]
            let fingerprint = counts[y] ?? -1
            if !refresh && y < year && checked == fingerprint { continue }
            report("Checking books from \(y)…")
            let base = calendar.date(from:DateComponents(year:y,month:1,day:1))!
            do {
                let data = try await api.call("/readdata/detail",["mode":"annually","baseTime":Int(base.timeIntervalSince1970)])
                guard data["shareInfo"] is WRObject || (num(data["totalReadTime"]) == 0 && data["totalReadTime"] != nil)
                else { throw WRFailure.format("\(y) book list") }
                try mergeHistory(data,year:y)
                library.checkedYears[String(y)] = y == year ? nil : fingerprint
            } catch let error as WRFailure where error.isRequestFailure {
                // A missing historical year cannot invalidate other years or block personal notes.
                if y == year || counts[y,default:0] > 0 || (registeredYear != nil && y >= registeredYear!) {
                    issues.append("Books from \(y) unavailable" + error.codeSuffix)
                }
            }
        }
        for id in Array(library.books.keys) {
            if let item = shelf[id] { library.books[id]?.enrich(item) }
        }
        try await checkpoint(library)
        // Use the official default page size. Unavailable catalogue pages must
        // not block resolving titles found in the reader's historical data.
        var catalogueReady = false
        do {
            try await notebooks()
            catalogueReady = true
        } catch let error as WRFailure where error.isRequestFailure {
            issues.append("Incomplete notebook list" + error.codeSuffix)
        }
        try await checkpoint(library)
        let unknown = library.books.values.filter { $0.title.isEmpty }.map(\.id).sorted()
        for (index,id) in unknown.enumerated() {
            report("Reading titles · \(index + 1) / \(unknown.count)")
            do {
                let item = try await api.call("/book/info",["bookId":id])
                let book = (item["book"] as? WRObject) ?? item
                if str(book["bookId"]) == id { library.books[id]?.enrich(book) }
            } catch let error as WRFailure where error.isRequestFailure { continue } // withdrawn titles stay visible as unresolved
            if index % 25 == 24 { try await checkpoint(library) }
        }
        try await checkpoint(library)
        let todo = library.books.values.filter {
            catalogueReady && ($0.tracked || (library.bulk && $0.remote > 0)) && (refresh || $0.fetched != $0.revision)
        }.sorted { $0.sort > $1.sort }
        for (index,var book) in todo.enumerated() {
            report("Syncing notes · \(index + 1) / \(todo.count)")
            do {
                try await notes(&book)
                library.books[book.id] = book
            } catch let error as WRFailure where error.isRequestFailure {
                if !issues.contains(where:{ $0.hasPrefix("Some notes") }) {
                    issues.append("Some notes unavailable" + error.codeSuffix)
                }
            }
            if index % 5 == 4 { try await checkpoint(library) }
        }
        if !issues.isEmpty {
            throw WRFailure.partial(issues.joined(separator:", ") + ". Other data saved. Try again later.")
        }
        library.lastSync = current
    }
    private func mergeHistory(_ data: WRObject, year: Int?) throws {
        let share = data["shareInfo"] as? WRObject ?? [:]
        for key in ["hadReadingBookIds","finishReadingBookIds"] {
            if let raw = share[key], !(raw is NSNull) {
                guard let ids = raw as? [Any], ids.allSatisfy({ !str($0).isEmpty }) else {
                    throw WRFailure.format("Reading history")
                }
            }
        }
        let finished = Set((share["finishReadingBookIds"] as? [Any] ?? []).map(str))
        let read = Set((share["hadReadingBookIds"] as? [Any] ?? []).map(str))
        for id in read.union(finished) where !id.isEmpty {
            var b = library.books[id] ?? WRBook(id:id)
            if let year { b.years.insert(year) }
            b.finished = b.finished || finished.contains(id)
            library.books[id] = b
        }
        for row in data["readLongest"] as? [WRObject] ?? [] {
            if let info = row["book"] as? WRObject { library.books[str(info["bookId"])]?.enrich(info) }
        }
    }
    private func notebooks() async throws {
        var cursor = 0, seen = Set<Int>(), ids = Set<String>(), expected = 0
        repeat {
            var args: WRObject = ["count":20]
            if cursor != 0 { args["lastSort"] = cursor }
            report("Checking notebooks · \(ids.count) found")
            let page = try await api.call("/user/notebooks",args)
            guard let rows = page["books"] as? [WRObject] else { throw WRFailure.format("notebook list") }
            expected = max(expected,num(page["totalBookCount"]))
            for row in rows {
                let info = row["book"] as? WRObject ?? [:]
                let id = str(row["bookId"] ?? info["bookId"])
                guard !id.isEmpty else { throw WRFailure.format("notebook details") }
                guard ids.insert(id).inserted else { continue }
                var b = library.books[id] ?? WRBook(id:id)
                b.enrich(info)
                b.sort = seconds(row["sort"])
                b.lines = num(row["noteCount"])
                b.thoughts = num(row["reviewCount"])
                b.finished = b.finished || num(row["markedStatus"]) == 1
                if b.remote > 0 || b.finished || library.books[id] != nil || num(row["readingProgress"]) > 0 {
                    library.books[id] = b
                }
            }
            if !flag(page["hasMore"]) {
                guard ids.count >= expected else { throw WRFailure.format("notebook page") }
                break
            }
            try await checkpoint(library)
            cursor = num(rows.last?["sort"])
            guard cursor > 0, seen.count < 10_000, seen.insert(cursor).inserted else { throw WRFailure.format("notebook page") }
        } while true
    }
    private func notes(_ b: inout WRBook) async throws {
        let marks = try await api.call("/book/bookmarklist",["bookId":b.id])
        guard let rows = marks["updated"] as? [WRObject] else { throw WRFailure.format("highlights") }
        var chapter = [String:String]()
        for ch in marks["chapters"] as? [WRObject] ?? [] { chapter[str(ch["chapterUid"])] = str(ch["title"]) }
        for m in rows where num(m["type"]) == 1 && !str(m["markText"]).isEmpty {
            guard !str(m["bookmarkId"]).isEmpty, ["",b.id].contains(str(m["bookId"])) else { throw WRFailure.format("highlight metadata") }
            let id = "highlight:" + str(m["bookmarkId"])
            b.notes[id] = WRNote(id:id,thought:false,content:str(m["markText"]),quote:"",
                                chapter:chapter[str(m["chapterUid"])] ?? "",created:seconds(m["createTime"]))
        }
        var cursor = 0, seen = Set<Int>(), reviewIDs = Set<String>(), expected = 0
        repeat {
            let page = try await api.call("/review/list/mine",["bookid":b.id,"count":20,"synckey":cursor])
            guard let reviews = page["reviews"] as? [WRObject] else { throw WRFailure.format("thoughts") }
            expected = max(expected,num(page["totalCount"]))
            for wrapper in reviews {
                guard let review = wrapper["review"] as? WRObject else { throw WRFailure.format("thought content") }
                let source = str(review["reviewId"] ?? wrapper["reviewId"])
                let text = str(review["content"])
                guard !source.isEmpty, ["",b.id].contains(str(review["bookId"])) else { throw WRFailure.format("thought metadata") }
                reviewIDs.insert(source)
                if text.isEmpty { continue }
                let id = "review:" + source
                b.notes[id] = WRNote(id:id,thought:true,content:text,quote:str(review["abstract"]),
                    chapter:str(review["chapterName"] ?? review["chapterTitle"] ?? chapter[str(review["chapterUid"])]),
                    created:seconds(review["createTime"]))
            }
            if !flag(page["hasMore"]) {
                guard reviewIDs.count >= expected else { throw WRFailure.format("thought page") }
                break
            }
            cursor = num(page["synckey"])
            guard cursor > 0, seen.count < 10_000, seen.insert(cursor).inserted else { throw WRFailure.format("thought page") }
        } while true
        b.fetched = b.revision
    }
}

extension WRLibrary {
    // Parse a complete local export before publishing anything. Reject unrelated
    // rows; file imports never change network permissions.
    func importing(_ data: Data) throws -> WRLibrary {
        var copy = self
        var rows = [WRObject]()
        if let all = try? JSONSerialization.jsonObject(with:data) as? [WRObject] {
            rows = all
        } else {
            for line in data.split(separator:0x0a) {
                guard let item = try? JSONSerialization.jsonObject(with:Data(line)) as? WRObject else { throw WRFailure.file }
                rows.append(item)
            }
        }
        guard !rows.isEmpty else { throw WRFailure.file }
        let date = ISO8601DateFormatter()
        for row in rows {
            let bid = str(row["book_id"]), kind = str(row["kind"]), source = str(row["source_id"])
            let content = str(row["content"]), title = str(row["book_title"])
            guard !bid.isEmpty, !source.isEmpty, ["highlight","review"].contains(kind),
                  !content.isEmpty, !title.isEmpty else { throw WRFailure.file }
            var b = copy.books[bid] ?? WRBook(id:bid)
            if b.title.isEmpty { b.title = title }
            if b.author.isEmpty { b.author = str(row["author"]) }
            let id = kind + ":" + source
            let stamp = date.date(from:str(row["created_at"]))?.timeIntervalSince1970 ?? 0
            b.notes[id] = WRNote(id:id,thought:kind == "review",content:content,quote:str(row["quote"]),
                                chapter:str(row["chapter"]),created:Int(stamp))
            copy.books[bid] = b
        }
        return copy
    }
}

struct WRDisk {
    let root: URL
    private var file: URL { root.appendingPathComponent("library.json") }
    func load() throws -> WRLibrary {
        guard FileManager.default.fileExists(atPath:file.path) else { return WRLibrary() }
        do { return try JSONDecoder().decode(WRLibrary.self,from:Data(contentsOf:file)) }
        catch { throw WRFailure.storage }
    }
    func save(_ library: WRLibrary) throws {
        do {
            let fm = FileManager.default
            try fm.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:root.path)
            try JSONEncoder().encode(library).write(to:file,options:.atomic)
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
            // Aggregate-only local receipt. No API material, identifiers or text.
            let summary = Receipt(counts:library.stats,lastSync:library.lastSync,lastCheck:library.lastCheck,
                                  connected:library.connected,automatic:library.automatic,bulk:library.bulk,
                                  issue:library.error,interrupted:library.interrupted ?? false)
            let receipt = root.appendingPathComponent("status.json")
            try JSONEncoder().encode(summary).write(to:receipt,options:.atomic)
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:receipt.path)
        } catch { throw WRFailure.storage }
    }
    struct Receipt: Codable {
        let counts: WRStats
        let lastSync, lastCheck: Int
        let connected, automatic, bulk: Bool
        let issue: String
        let interrupted: Bool
    }
}
