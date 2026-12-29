import Foundation
import CoreFoundation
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
    var display: String { title.isEmpty ? jxText("Title pending · %1$@", id.suffix(6)) : title }
    var state: String { finished ? jxText("Finished") : !years.isEmpty || lastRead > 0 ? jxText("Read") : jxText("In library") }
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
struct WRYearGap: Codable, Equatable {
    let fingerprint: Int?
    let code: Int?
}

struct WRLibrary: Codable {
    var account = ""
    var connected = false, automatic = true, bulk = false
    var checkedYears = [String:Int]()
    // Optional for pre-3.3 libraries. New writes keep codes and years separate from labels.
    var pendingYears: [String:WRYearGap]?
    var failedYears: [Int] {
        (pendingYears ?? [:]).keys.compactMap { Int($0) }.sorted(by: >)
    }
    var syncIssue: String {
        let gaps = failedYears.map { year in
            jxText("Books from %1$@ unavailable", year) + (pendingYears?[String(year)]?.code.map { WRFailure.remote($0).codeSuffix } ?? "")
        }
        return (gaps + [error]).filter { !$0.isEmpty }.joined(separator:", ")
    }
    var books = [String:WRBook]()
    var lastSync = 0
    var lastCheck = 0
    var interrupted: Bool?
    var repairedInitialSync: Bool?
    var error = ""
    // Import only the two exact legacy receipt formats. A year embedded in an
    // unrelated error is never a retry target. Loading a library makes no requests.
    mutating func importLegacyGaps(currentYear:Int) {
        guard pendingYears == nil, !error.isEmpty else { return }
        let formats = [
            ("。已保存其余内容，可稍后重试。","、",#"^([0-9]{4}) 年书目暂不可用(?:（错误 (-?[0-9]{1,8})）)?$"#),
            (". Other data saved. Try again later.",", ",#"^Books from ([0-9]{4}) unavailable(?: \(error (-?[0-9]{1,8})\))?$"#)
        ]
        for (suffix,separator,pattern) in formats where error.hasSuffix(suffix) {
            guard let regex = try? NSRegularExpression(pattern:pattern) else { return }
            var preserved = [String]()
            var gaps = [String:WRYearGap]()
            for part in String(error.dropLast(suffix.count)).components(separatedBy:separator) {
                let text = part as NSString
                guard let match = regex.firstMatch(in:part,range:NSRange(location:0,length:text.length)),
                      let year = Int(text.substring(with:match.range(at:1))), year >= 2015, year <= currentYear
                else { preserved.append(part); continue }
                let code = match.range(at:2)
                gaps[String(year)] = WRYearGap(fingerprint:nil,code:code.location == NSNotFound ? nil : Int(text.substring(with:code)))
            }
            if !gaps.isEmpty {
                pendingYears = gaps
                error = preserved.joined(separator:separator)
            }
        }
    }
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
        case .auth: return jxText("Authorization failed. Update your WeRead key in Settings.")
        case .account: return jxText("Use the original account or remove its local reading data before switching accounts.")
        case .blocked: return jxText("WeRead has limited requests. Progress saved. Try again later.")
        case .remote(let code): return jxText("WeRead error %1$@. Try again later.", code)
        case .partial(let details): return details
        case .gateway: return jxText("WeRead did not return this data. Check authorization or try again later.")
        case .format(let step): return jxText("Incomplete %1$@. Your data is intact. Try again later.", step)
        case .upgrade: return jxText("WeRead requires a newer client. Update Jianxiang and try again.")
        case .storage: return jxText("Check permissions and available space for the reading library.")
        case .secret: return jxText("Keychain is unavailable. Unlock this Mac and reconnect.")
        case .file: return jxText("Choose a complete JSON or JSONL notes export from weread-cli.")
        case .network: return jxText("Connection lost. Progress saved. Reconnect to resume.")
        case .busy: return jxText("Sync in progress. Try again later.")
        }
    }
    var isRequestFailure: Bool {
        switch self {
        case .gateway, .remote, .format: return true
        default: return false
        }
    }
    var remoteCode: Int? {
        if case .remote(let code) = self { return code }
        return nil
    }
    var codeSuffix: String {
        if case .remote(let code) = self { return jxText(" (error %1$@)", code) }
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
        report(jxText("Checking your WeRead account…"))
        let user = try await api.call("/user",[:])
        let id = str(user["userVid"])
        guard !id.isEmpty, id != "0" else { throw WRFailure.format(jxText("account details")) }
        let account = SHA256.hash(data:Data(("weread:" + id).utf8)).map { String(format:"%02x",$0) }.joined()
        guard library.account.isEmpty || library.account == account else { throw WRFailure.account }
        library.account = account
    }
    private func fetchYear(_ y: Int, currentYear: Int, fingerprint: Int?) async throws {
        report(jxText("Checking books from %1$@…", y))
        guard let base = calendar.date(from:DateComponents(year:y,month:1,day:1))
        else { throw WRFailure.format(jxText("Reading history")) }
        let data = try await api.call("/readdata/detail",["mode":"annually","baseTime":Int(base.timeIntervalSince1970)])
        try Task.checkCancellation()
        guard data["shareInfo"] is WRObject || (data["shareInfo"] == nil && str(data["totalReadTime"]) == "0")
        else { throw WRFailure.format(jxText("%1$@ book list", y)) }
        try mergeHistory(data,year:y)
        library.checkedYears[String(y)] = y == currentYear ? nil : fingerprint
        library.pendingYears?[String(y)] = nil
    }
    // An annual 499 does not establish whether a year is empty. Only an
    // explicit retry may request monthly reports. Do not change the library
    // until all twelve replies are both scoped to the request and complete.
    private func recoverMonths(_ y: Int, fingerprint: Int?) async throws {
        func integer(_ x: Any?) throws -> Int {
            if let v = x as? NSNumber, CFGetTypeID(v) == CFBooleanGetTypeID() { throw WRFailure.remote(499) }
            guard let n = Int(str(x)), n >= 0 else { throw WRFailure.remote(499) }
            return n
        }
        var read = Set<String>(), finished = Set<String>()
        var total = 0
        for m in 1...12 {
            try Task.checkCancellation()
            report(jxText("Checking %1$@ · month %2$@ of 12…",y,m))
            guard let d = calendar.date(from:DateComponents(year:y,month:m,day:15,hour:12)) else {
                throw WRFailure.remote(499)
            }
            let response = try await api.call("/readdata/detail",["mode":"monthly","baseTime":Int(d.timeIntervalSince1970)])
            try Task.checkCancellation()
            let stamp = seconds(response["baseTime"])
            guard stamp > 0, calendar.isDate(Date(timeIntervalSince1970:TimeInterval(stamp)),equalTo:d,toGranularity:.month),
                  let share = response["shareInfo"] as? WRObject else { throw WRFailure.remote(499) }
            let duration = try integer(response["totalReadTime"])
            guard duration <= 31*86400 else { throw WRFailure.remote(499) }
            total += duration
            func ids(_ prefix: String) throws -> Set<String> {
                guard let list = share[prefix+"BookIds"] as? [Any],
                      list.count == (try integer(share[prefix+"Count"])) else { throw WRFailure.remote(499) }
                let valid = try list.map { value -> String in
                    if let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { throw WRFailure.remote(499) }
                    let id = str(value)
                    guard !id.isEmpty, id != "0" else { throw WRFailure.remote(499) }
                    return id
                }
                guard Set(valid).count == valid.count else { throw WRFailure.remote(499) }
                return Set(valid)
            }
            let monthlyRead = try ids("hadReading")
            let monthlyFinished = try ids("finishReading")
            guard duration == 0 || !monthlyRead.isEmpty || !monthlyFinished.isEmpty else {
                throw WRFailure.remote(499)
            }
            read.formUnion(monthlyRead)
            finished.formUnion(monthlyFinished)
        }
        let all = read.union(finished)
        guard (fingerprint ?? -1) < 0 || fingerprint == total,
              library.books.values.filter({ $0.years.contains(y) }).allSatisfy({ all.contains($0.id) })
        else { throw WRFailure.remote(499) }
        try Task.checkCancellation()
        try mergeHistory(["shareInfo":["hadReadingBookIds":Array(read),"finishReadingBookIds":Array(finished)]],year:y)
        library.checkedYears[String(y)] = fingerprint ?? -1
        library.pendingYears?[String(y)] = nil
    }
    func run(only: String? = nil, refresh: Bool = false, retryYear: Int? = nil) async throws {
        let year = calendar.component(.year,from:Date(timeIntervalSince1970:TimeInterval(current)))
        if let y = retryYear {
            guard only == nil, !refresh, y >= 2015, y <= year,
                  let gap = library.pendingYears?[String(y)] else { throw WRFailure.format(jxText("Reading history")) }
            do {
                if gap.code == 499 && y < year {
                    try await recoverMonths(y,fingerprint:gap.fingerprint)
                } else {
                    try await fetchYear(y,currentYear:year,fingerprint:gap.fingerprint)
                }
            } catch let problem as WRFailure where problem.isRequestFailure {
                library.pendingYears?[String(y)] = WRYearGap(fingerprint:gap.fingerprint,code:gap.code == 499 ? 499 : problem.remoteCode)
                throw problem
            }
            return
        }
        if let id = only {
            guard var book = library.books[id] else { throw WRFailure.format(jxText("book list")) }
            report(jxText("Syncing highlights and thoughts…"))
            try await notes(&book)
            book.tracked = true
            library.books[id] = book
            return
        }
        report(jxText("Checking your reading history…"))
        let overall = try await api.call("/readdata/detail", ["mode":"overall","baseTime":0])
        func yearOf(_ stamp: Int) -> Int { calendar.component(.year,from:Date(timeIntervalSince1970:TimeInterval(stamp))) }
        let buckets = overall["readTimes"] as? WRObject ?? [:]
        var counts = [Int:Int]()
        for (key,value) in buckets {
            let y = yearOf(seconds(key))
            if (2015...year).contains(y) { counts[y] = num(value) }
        }
        let registration = yearOf(seconds(overall["registTime"]))
        guard !counts.isEmpty || registration >= 2015 || overall["shareInfo"] != nil || overall["totalReadTime"] != nil
        else { throw WRFailure.format(jxText("annual statistics")) }
        let registeredYear = (2015...year).contains(registration) ? registration : nil
        let firstBucket = counts.keys.min()
        let earliestGap = library.failedYears.filter { $0 >= 2015 && $0 <= year }.min()
        let start = min(registeredYear ?? firstBucket ?? 2015, firstBucket ?? year, earliestGap ?? year)
        var issues = [String]()
        try mergeHistory(overall,year:nil)
        var shelf = [String:WRObject]()
        let listing = try await api.call("/shelf/sync",[:])
        guard let items = listing["books"] as? [WRObject] else { throw WRFailure.format(jxText("bookshelf")) }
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
            let pending = library.pendingYears?[String(y)] != nil
            if !refresh && !pending && y < year && checked == fingerprint { continue }
            do {
                try await fetchYear(y,currentYear:year,fingerprint:fingerprint)
            } catch let error as WRFailure where error.isRequestFailure {
                if pending || y == year || counts[y,default:0] > 0 || (registeredYear.map { y >= $0 } ?? false) {
                    if library.pendingYears == nil { library.pendingYears = [:] }
                    library.pendingYears?[String(y)] = WRYearGap(fingerprint:fingerprint,code:error.remoteCode)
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
            issues.append(jxText("Incomplete notebook list") + error.codeSuffix)
        }
        try await checkpoint(library)
        let unknown = library.books.values.filter { $0.title.isEmpty }.map(\.id).sorted()
        for (index,id) in unknown.enumerated() {
            report(jxText("Reading titles · %1$@ / %2$@", index + 1, unknown.count))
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
        var notesFailed = false
        for (index,var book) in todo.enumerated() {
            report(jxText("Syncing notes · %1$@ / %2$@", index + 1, todo.count))
            do {
                try await notes(&book)
                library.books[book.id] = book
            } catch let error as WRFailure where error.isRequestFailure {
                if !notesFailed {
                    notesFailed = true
                    issues.append(jxText("Some notes unavailable") + error.codeSuffix)
                }
            }
            if index % 5 == 4 { try await checkpoint(library) }
        }
        library.error = issues.joined(separator:", ")
        if !library.syncIssue.isEmpty {
            throw WRFailure.partial(library.syncIssue + jxText(". Other data saved. Try again later."))
        }
        library.lastSync = current
    }
    private func mergeHistory(_ data: WRObject, year: Int?) throws {
        let share = data["shareInfo"] as? WRObject ?? [:]
        for key in ["hadReadingBookIds","finishReadingBookIds"] {
            if let raw = share[key], !(raw is NSNull) {
                guard let ids = raw as? [Any], ids.allSatisfy({ !str($0).isEmpty }) else {
                    throw WRFailure.format(jxText("Reading history"))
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
            report(jxText("Checking notebooks · %1$@ found", ids.count))
            let page = try await api.call("/user/notebooks",args)
            guard let rows = page["books"] as? [WRObject] else { throw WRFailure.format(jxText("notebook list")) }
            expected = max(expected,num(page["totalBookCount"]))
            for row in rows {
                let info = row["book"] as? WRObject ?? [:]
                let id = str(row["bookId"] ?? info["bookId"])
                guard !id.isEmpty else { throw WRFailure.format(jxText("notebook details")) }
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
                guard ids.count >= expected else { throw WRFailure.format(jxText("notebook page")) }
                break
            }
            try await checkpoint(library)
            cursor = num(rows.last?["sort"])
            guard cursor > 0, seen.count < 10_000, seen.insert(cursor).inserted else { throw WRFailure.format(jxText("notebook page")) }
        } while true
    }
    private func notes(_ b: inout WRBook) async throws {
        let marks = try await api.call("/book/bookmarklist",["bookId":b.id])
        guard let rows = marks["updated"] as? [WRObject] else { throw WRFailure.format(jxText("highlights")) }
        var chapter = [String:String]()
        for ch in marks["chapters"] as? [WRObject] ?? [] { chapter[str(ch["chapterUid"])] = str(ch["title"]) }
        for m in rows where num(m["type"]) == 1 && !str(m["markText"]).isEmpty {
            guard !str(m["bookmarkId"]).isEmpty, ["",b.id].contains(str(m["bookId"])) else { throw WRFailure.format(jxText("highlight metadata")) }
            let id = "highlight:" + str(m["bookmarkId"])
            b.notes[id] = WRNote(id:id,thought:false,content:str(m["markText"]),quote:"",
                                chapter:chapter[str(m["chapterUid"])] ?? "",created:seconds(m["createTime"]))
        }
        var cursor = 0, seen = Set<Int>(), reviewIDs = Set<String>(), expected = 0
        repeat {
            let page = try await api.call("/review/list/mine",["bookid":b.id,"count":20,"synckey":cursor])
            guard let reviews = page["reviews"] as? [WRObject] else { throw WRFailure.format(jxText("thoughts")) }
            expected = max(expected,num(page["totalCount"]))
            for wrapper in reviews {
                guard let review = wrapper["review"] as? WRObject else { throw WRFailure.format(jxText("thought content")) }
                let source = str(review["reviewId"] ?? wrapper["reviewId"])
                let text = str(review["content"])
                guard !source.isEmpty, ["",b.id].contains(str(review["bookId"])) else { throw WRFailure.format(jxText("thought metadata")) }
                reviewIDs.insert(source)
                if text.isEmpty { continue }
                let id = "review:" + source
                b.notes[id] = WRNote(id:id,thought:true,content:text,quote:str(review["abstract"]),
                    chapter:str(review["chapterName"] ?? review["chapterTitle"] ?? chapter[str(review["chapterUid"])]),
                    created:seconds(review["createTime"]))
            }
            if !flag(page["hasMore"]) {
                guard reviewIDs.count >= expected else { throw WRFailure.format(jxText("thought page")) }
                break
            }
            cursor = num(page["synckey"])
            guard cursor > 0, seen.count < 10_000, seen.insert(cursor).inserted else { throw WRFailure.format(jxText("thought page")) }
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
        do {
            var value = try JSONDecoder().decode(WRLibrary.self,from:Data(contentsOf:file))
            var calendar = Calendar(identifier:.gregorian)
            calendar.timeZone = TimeZone(identifier:"Asia/Shanghai")!
            value.importLegacyGaps(currentYear:calendar.component(.year,from:Date()))
            return value
        }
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
                                  issue:library.syncIssue,interrupted:library.interrupted ?? false)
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
