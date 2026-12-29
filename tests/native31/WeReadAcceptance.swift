import AppKit
import SwiftUI

private final class Fixture: WRFetching {
    var vid = 5678, mode = "initial", revision = 0
    var calls = [String]()
    var annual = [Int]()
    func call(_ name: String, _ args: WRObject) async throws -> WRObject {
        try Task.checkCancellation()
        calls.append(name)
        switch name {
        case "/user": return ["userVid":vid]
        case "/readdata/detail":
            let ts = args["baseTime"] as! Int
            if ts == 0 {
                return ["registTime":1736049600, "readTimes":["1735660800":930,"1767196800":700]]
            }
            annual.append(ts)
            if ts == 1735660800 {
                if mode == "yearUnavailable" { throw WRFailure.remote(-1102) }
                if mode == "badYear" { return ["shareInfo":["hadReadingBookIds":["leak"],"finishReadingBookIds":[false,[:]]]] }
                return ["shareInfo":["hadReadingBookIds":["a",1234],"finishReadingBookIds":[1234]]]
            }
            precondition(ts == 1767196800 && args["mode"] as? String == "annually")
            return ["shareInfo":["hadReadingBookIds":["a","b"],"finishReadingBookIds":["b"],"hadReadingAlbumIds":["audio"]]]
        case "/shelf/sync":
            return ["books":[["bookId":"b","title":"沿着河岸","author":"王林"],
                             ["bookId":"unread","title":"只在书架","author":"王林"]]]
        case "/book/info":
            if mode == "catalogueUnavailable" && args["bookId"] as? String == "a" {
                return ["bookId":"a","title":"山谷里的灯","author":"白鹭"]
            }
            precondition(args["bookId"] as? String == "1234")
            return ["bookId":"1234","title":"已经移出书架","author":"白鹭"]
        case "/user/notebooks":
            precondition(args["count"] as? Int == 20)
            if mode == "catalogueUnavailable" { throw WRFailure.remote(-1001) }
            let next = args["lastSort"] as? Int
            if next == nil || mode == "loop" {
                return ["books":[["bookId":"a","book":["bookId":"a","title":"山谷里的灯","author":"白鹭"],
                                  "noteCount":1,"reviewCount":2,"bookmarkCount":9,"sort":1770100000+revision]],
                        "totalBookCount":2,"hasMore":true]
            }
            precondition(next == 1770100000+revision)
            return ["books":[["bookId":"c","book":["bookId":"c","title":"林中来信","author":"林南"],
                              "noteCount":1,"reviewCount":0,"sort":1736050000]],"totalBookCount":2,"hasMore":0]
        case "/book/bookmarklist":
            let id = args["bookId"] as! String
            return ["updated":[["type":1,"bookmarkId":"x","bookId":id,"chapterUid":3,"createTime":1768899990,
                               "markText":revision == 0 ? "春天来临时，山谷的雪先融化了。" : "修订的划线"],
                              ["type":0,"bookmarkId":"marker","markText":"仅书签"]],
                    "chapters":[["chapterUid":3,"title":"第三章 · 春雪"]]]
        case "/review/list/mine":
            precondition(args["count"] as? Int == 20)
            guard args["bookid"] as? String == "a" else { return ["reviews":[],"hasMore":0] }
            if args["synckey"] as? Int == 0 || mode == "broken" {
                return ["reviews":[["review":["reviewId":"x","createTime":1768900030,"content":"下次去看一看雪水流向哪里。",
                                          "abstract":"顺流而下，小溪在平原汇成江河。","chapterName":"第三章 · 春雪"]]],
                        "synckey":43,"hasMore":1,"totalCount":2]
            }
            precondition(args["synckey"] as? Int == 43)
            return ["reviews":[["reviewId":"y","review":["createTime":1768100000,"content":"读完后，想给一位朋友写信。"]]],"hasMore":0,"totalCount":2]
        default: fatalError("Unexpected API")
        }
    }
}
private final class Months: WRFetching {
    var mode = "empty"
    var months = [Int]()
    func call(_ name:String, _ args:WRObject) async throws -> WRObject {
        precondition(name == "/readdata/detail" && args["mode"] as? String == "monthly")
        var cal = Calendar(identifier:.gregorian)
        cal.timeZone = TimeZone(identifier:"Asia/Shanghai")!
        let date = Date(timeIntervalSince1970:TimeInterval(args["baseTime"] as! Int))
        precondition(cal.component(.year,from:date)==2016)
        let m = cal.component(.month,from:date)
        months.append(m)
        let stamp = cal.date(from:DateComponents(year:2016,month:m,day:1))!
        let ids = mode != "empty" && [1,4].contains(m) ? ["a"] : []
        let done = m == 4 ? ids : []
        var meta:WRObject = ["hadReadingBookIds":ids,"hadReadingCount":ids.count,
                             "finishReadingBookIds":done,"finishReadingCount":done.count]
        var row:WRObject = ["baseTime":Int(stamp.timeIntervalSince1970),"totalReadTime":ids.count * 10]
        if m == 11 {
            switch mode {
            case "wrong": row["baseTime"] = 1735660800
            case "duplicate": row["baseTime"] = Int(cal.date(byAdding:.month,value:-1,to:stamp)!.timeIntervalSince1970)
            case "partial": meta["hadReadingCount"] = 1
            case "blank": meta["finishReadingBookIds"] = nil
            case "garbled": row["totalReadTime"] = false
            case "unlisted": row["totalReadTime"] = 42
            case "booleanID":
                meta["hadReadingBookIds"] = [true]
                meta["hadReadingCount"] = 1
            case "duplicateID":
                meta["hadReadingBookIds"] = ["a","a"]
                meta["hadReadingCount"] = 2
            case "cancel": throw CancellationError()
            case "blocked": throw WRFailure.blocked
            case "reject": throw WRFailure.remote(499)
            default: break
            }
        }
        row["shareInfo"] = meta
        return row
    }
}

enum TestReading {
    static var checks = 0
    static func check(_ result: Bool) {
        checks += 1
        precondition(result,"Check failed \(checks)")
    }
    @MainActor static func main() async throws {
        let api = Fixture()
        let now = Date(timeIntervalSince1970:1788000000)
        var saves = 0
        let engine = WRSync(api,WRLibrary(),now:now,checkpoint:{ _ in saves += 1 })
        try await engine.authenticate()
        try await engine.run()
        var l = engine.library
        check(saves >= 2 && l.stats.books == 4 && l.stats.finished == 2)
        check(l.books["a"]?.years == Set([2025,2026]) && l.books["1234"]?.title == "已经移出书架")
        check(l.books["unread"] == nil && l.books["audio"] == nil)
        check(l.stats.waiting == 2 && l.stats.lines == 0 && !api.calls.contains("/review/list/mine"))
        try await engine.run(only:"a")
        l = engine.library
        check(l.stats.lines == 1 && l.stats.thoughts == 2 && l.books["a"]?.tracked == true)
        check(l.books["a"]?.notes["review:x"]?.quote.contains("平原") == true)
        check(l.books["a"]?.notes["highlight:x"]?.chapter.contains("第三章") == true)
        check(l.searchHits("白鹭",since:nil).count == 2)
        check(l.searchHits("山谷",since:nil).count == 1)
        check(l.searchHits("雪水",since:nil).first?.kind == "weread")
        check(l.searchHits("小溪",since:nil).count == 1)
        check(l.searchHits("小溪",since:.distantFuture).isEmpty)
        var longNote = l
        longNote.books["a"]?.notes["late"] = WRNote(id:"late",thought:true,
            content: String(repeating:"river ",count:80) + "marsh marigolds",quote:"",chapter:"",created:10)
        let matches = longNote.searchHits("marigolds",since:nil)
        check(matches.count == 1 && matches[0].evidence.joined().contains("marigolds"))
        check(longNote.books["a"]?.matchingNotes("marigolds").first?.id == "late")
        let excerpt = matches[0].preview(matching: "MARIGOLDS")
        check(String(excerpt.characters.prefix(22)).contains("marigolds"))
        check(excerpt.runs.contains { $0.backgroundColor != nil })
        api.calls.removeAll(); api.annual.removeAll()
        try await engine.run()
        check(!api.calls.contains("/book/bookmarklist") && api.annual.count == 1 && !api.calls.contains("/book/info"))
        check(engine.library.books == l.books)
        api.revision = 1
        api.mode = "broken"
        do { try await engine.run(); fatalError("Repeated cursor accepted") } catch WRFailure.partial(let detail) { check(detail.contains("Some notes")) }
        check(engine.library.books["a"]?.notes == l.books["a"]?.notes)
        check(engine.library.books["a"]?.revision != engine.library.books["a"]?.fetched)
        api.mode = "initial"
        try await engine.run()
        check(engine.library.stats.lines == 1 && engine.library.stats.thoughts == 2)
        check(engine.library.books["a"]?.notes["highlight:x"]?.content == "修订的划线")
        api.mode = "loop"
        do { try await engine.run(); fatalError("Notebook loop accepted") } catch WRFailure.partial(let detail) { check(detail.contains("notebook list")) }
        api.mode = "initial"
        engine.library.bulk = true
        try await engine.run()
        check(engine.library.stats.lines == 2 && engine.library.stats.thoughts == 2)
        api.vid = 7890
        do { try await engine.authenticate(); fatalError("Wrong account accepted") } catch WRFailure.account {}
        let export = Data(#"{"book_id":"a","book_title":"山谷里的灯","kind":"review","content":"更正","source_id":"x"}"#.utf8)
        let imported = try l.importing(export)
        let importedTwice = try imported.importing(Data("[".utf8) + export + Data("]".utf8))
        check(importedTwice.books == imported.books && imported.stats.thoughts == 2 && imported.books["a"]?.notes["review:x"]?.content == "更正")
        do { _ = try l.importing(export + Data("\n{}".utf8)); fatalError("Partial file accepted") } catch WRFailure.file {}
        check(try WRGateway.decode(Data(#"{"upgrade_info":{},"books":[]}"#.utf8),status:200)["books"] != nil)
        do { _ = try WRGateway.decode(Data(#"{"upgrade_info":{}}"#.utf8),status:200); fatalError("Upgrade ignored") } catch WRFailure.upgrade {}
        do { _ = try WRGateway.decode(Data(),status:429); fatalError("Rate limit ignored") } catch WRFailure.blocked {}
        check(!WRReader.due(l,now:4000))
        l.connected = true
        l.lastCheck = 20
        check(WRReader.due(l,now:3620) && !WRReader.due(l,now:3619))
        l.automatic = false
        check(!WRReader.due(l,now:4000))
        l.automatic = true
        let disk = WRDisk(root:FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at:disk.root) }
        try disk.save(l)
        check(try disk.load().books == l.books)
        let receipt = try String(contentsOf:disk.root.appendingPathComponent("status.json"),encoding:.utf8)
        check(!receipt.contains("山谷") && !receipt.contains(l.account) && !receipt.contains("雪水"))
        check(try FileManager.default.attributesOfItem(atPath:disk.root.appendingPathComponent("library.json").path)[.posixPermissions] as? Int == 0o600)
        // Lose the acknowledgement after writing a page, then restart with only the disk state.
        let replay = WRDisk(root: disk.root.appendingPathComponent("replay"))
        let retryAPI = Fixture()
        let interrupted = WRSync(retryAPI,l,now:now,checkpoint:{ partial in
            try replay.save(partial)
            throw WRFailure.network
        })
        try await interrupted.authenticate()
        do { try await interrupted.run(); fatalError("Lost reply was accepted") } catch WRFailure.network {}
        let resumed = WRSync(retryAPI,try replay.load(),now:now)
        try await resumed.authenticate()
        try await resumed.run()
        try await resumed.run()
        check(resumed.library.books == l.books)
        check(resumed.library.stats.lines == 1 && resumed.library.stats.thoughts == 2)
        let task = Task { try await Task.sleep(nanoseconds:100_000_000); try await engine.run() }
        task.cancel()
        do { try await task.value; fatalError("Cancelled sync completed") } catch is CancellationError {}
        let partialAPI = Fixture()
        partialAPI.mode = "catalogueUnavailable"
        let partial = WRSync(partialAPI,WRLibrary(),now:now)
        try await partial.authenticate()
        do { try await partial.run(); fatalError("partial response marked complete") }
        catch WRFailure.partial(let error) { check(error.contains("notebook list") && error.contains("-1001")) }
        check(partial.library.books["1234"]?.title == "已经移出书架")
        check(partial.library.lastSync == 0)
        partialAPI.mode = "initial"
        try await partial.run()
        check(partial.library.stats.books == 4 && partial.library.stats.waiting == 2)
        partialAPI.mode = "yearUnavailable"
        let year = WRSync(partialAPI,WRLibrary(),now:now)
        try await year.authenticate()
        do { try await year.run(); fatalError("skipped a year") }
        catch WRFailure.partial(let error) { check(error.contains("2025") && error.contains("-1102")) }
        check(year.library.stats.waiting == 2 && year.library.checkedYears["2025"] == nil)
        check(year.library.failedYears == [2025])
        let savedGap = try JSONEncoder().encode(year.library)
        let retry = WRSync(partialAPI,try JSONDecoder().decode(WRLibrary.self,from:savedGap),now:now)
        partialAPI.calls.removeAll()
        partialAPI.annual.removeAll()
        do { try await retry.run(retryYear:2026); fatalError("unrequested year") } catch WRFailure.format {}
        check(partialAPI.calls.isEmpty)
        partialAPI.mode = "badYear"
        do { try await retry.run(retryYear:2025); fatalError("invalid response") } catch WRFailure.format {}
        check(retry.library.books == year.library.books && retry.library.failedYears == [2025])
        partialAPI.mode = "initial"
        retry.library.error = "Incomplete notebook list"
        try await retry.run(retryYear:2025)
        check(partialAPI.calls == ["/readdata/detail","/readdata/detail"] && partialAPI.annual == [1735660800,1735660800])
        check(retry.library.failedYears.isEmpty && retry.library.checkedYears["2025"] == 930)
        check(retry.library.books["a"]?.years == [2025,2026] && retry.library.lastSync == 0)
        check(retry.library.syncIssue == "Incomplete notebook list")
        partialAPI.mode = "initial"
        try await year.run()
        check(year.library.books["a"]?.years == [2025,2026] && year.library.lastSync > 0)
        var failed = WRLibrary()
        failed.error = WRFailure.gateway.message
        failed.connected = true
        failed.lastCheck = 99
        check(WRReader.due(failed,now:100))
        failed.automatic = false
        check(!WRReader.due(failed,now:100))
        failed.automatic = true
        failed.repairedInitialSync = true
        check(!WRReader.due(failed,now:100))
        let client = Fixture()
        let serviceDisk = WRDisk(root:disk.root.appendingPathComponent("simulated"))
        var saved = false, interactive = false
        let credentials = WRAccess(client:{ key, allowed in
            interactive = allowed
            if !saved && key == nil { throw WRFailure.secret }
            return client
        },save:{ _ in saved = true },remove:{ saved = false })
        let reader = WRReader()
        try reader.simulate(credentials,at:serviceDisk)
        @MainActor func idle() async throws {
            for _ in 0..<500 where reader.running { try await Task.sleep(nanoseconds:10_000_000) }
            check(!reader.running && reader.issue.isEmpty)
        }
        reader.sync(token:" \n ",auto:true)
        check(!saved && !reader.running)
        reader.sync(token:"test-placeholder",auto:true)
        try await idle()
        check(saved && interactive && reader.library.connected && reader.stats.books == 4)
        check(try serviceDisk.load().interrupted == false)
        reader.sync(only:"a")
        try await idle()
        check(reader.stats.lines == 1 && reader.stats.thoughts == 2)
        let sourceBook = reader.library.books["a"]!
        let reflection = sourceBook.notes.values.first { $0.thought && !$0.quote.isEmpty }!
        let citation = reflection.citation(in:sourceBook)!
        check(citation.contains(reflection.quote) && !citation.contains(reflection.content))
        check(citation.contains(sourceBook.title) && citation.contains(reflection.chapter) && citation.contains(sourceBook.author))
        check(sourceBook.notes.values.first { $0.thought && $0.quote.isEmpty }!.citation(in:sourceBook) == nil)
        client.calls.removeAll()
        reader.sync(background:true)
        try await idle()
        check(!interactive && !client.calls.contains("/review/list/mine"))
        client.revision = 2
        reader.sync(background:true)
        try await idle()
        check(try serviceDisk.load().books["a"]?.notes["highlight:x"]?.content == "修订的划线")
        client.mode = "yearUnavailable"
        reader.sync(refresh:true)
        for _ in 0..<500 where reader.running { try await Task.sleep(nanoseconds:10_000_000) }
        let beforeRetry = try serviceDisk.load()
        check(beforeRetry.failedYears == [2025] && reader.issue.contains("2025"))
        client.calls.removeAll()
        client.annual.removeAll()
        client.mode = "initial"
        reader.sync(retryYear:2025)
        try await idle()
        let afterRetry = try serviceDisk.load()
        check(client.calls == ["/user","/readdata/detail"] && client.annual == [1735660800])
        check(afterRetry.failedYears.isEmpty && beforeRetry.books == afterRetry.books)
        check(beforeRetry.lastSync == afterRetry.lastSync && beforeRetry.lastCheck == afterRetry.lastCheck && afterRetry.automatic)
        reader.automatic(false)
        check(try serviceDisk.load().automatic == false)
        reader.sync()
        reader.stop()
        try await idle()
        check(!reader.library.automatic && reader.stats.thoughts == 2)
        var snapshot = try serviceDisk.load()
        snapshot.automatic = true
        snapshot.interrupted = true
        check(WRReader.due(snapshot,now:snapshot.lastCheck))
        let jsonFile = try String(contentsOf:serviceDisk.root.appendingPathComponent("library.json"),encoding:.utf8)
        check(!jsonFile.contains("test-placeholder"))
        reader.disconnect(remove:false)
        check(!reader.library.connected && !saved && reader.stats.thoughts == 2 && !reader.library.automatic)
        reader.disconnect(remove:true)
        check(try serviceDisk.load().books.isEmpty && reader.library.account.isEmpty)
        let oldDisk = WRDisk(root:disk.root.appendingPathComponent("old"))
        var old = WRLibrary()
        var baseline = l
        baseline.pendingYears = ["2016":WRYearGap(fingerprint:nil,code:499),
                                 "2017":WRYearGap(fingerprint:0,code:-12)]
        let monthly = Months()
        let empty = WRSync(monthly,baseline,now:now)
        try await empty.run(retryYear:2016)
        check(monthly.months == Array(1...12) && empty.library.books == baseline.books)
        check(empty.library.checkedYears["2016"] == -1 && empty.library.failedYears == [2017])
        check(empty.library.lastSync == baseline.lastSync && empty.library.lastCheck == baseline.lastCheck)
        monthly.mode = "books"
        let recoveredBooks = WRSync(monthly,baseline,now:now)
        try await recoveredBooks.run(retryYear:2016)
        check(recoveredBooks.library.books["a"]?.years.contains(2016) == true)
        check(recoveredBooks.library.books["a"]?.finished == true)
        check(recoveredBooks.library.books["a"]?.notes == baseline.books["a"]?.notes)
        for mode in ["wrong","duplicate","partial","blank","garbled","unlisted","booleanID",
                     "duplicateID","cancel","blocked","reject","mismatch","stale"] {
            var value = baseline
            if mode == "mismatch" { value.pendingYears?["2016"] = WRYearGap(fingerprint:55,code:499) }
            if mode == "stale" { value.books["other"] = WRBook(id:"other",years:[2016]) }
            monthly.mode = mode
            let invalid = WRSync(monthly,value,now:now)
            do {
                try await invalid.run(retryYear:2016)
                fatalError("unverified months accepted")
            } catch is CancellationError { check(mode == "cancel") }
              catch WRFailure.blocked { check(mode == "blocked") }
              catch WRFailure.remote(499) { check(mode != "blocked" && mode != "cancel") }
            check(invalid.library.books == value.books && invalid.library.checkedYears == value.checkedYears)
            check(invalid.library.failedYears == [2017,2016])
        }
        old.error = "2016 年书目暂不可用（错误 499）。已保存其余内容，可稍后重试。"
        try oldDisk.save(old)
        let recovered = try oldDisk.load()
        check(recovered.failedYears == [2016] && recovered.pendingYears?["2016"]?.code == 499 && recovered.error.isEmpty)
        old.error = "Books from 2025 unavailable (error -1102), Books from 2019 unavailable, Incomplete notebook list. Other data saved. Try again later."
        old.importLegacyGaps(currentYear:2026)
        check(old.failedYears == [2025,2019] && old.error == "Incomplete notebook list")
        let scoped = WRSync(partialAPI,old,now:now)
        try await scoped.run(retryYear:2025)
        check(scoped.library.failedYears == [2019] && scoped.library.syncIssue.contains("notebook list"))
        var invalid = WRLibrary()
        invalid.error = "2025 was mentioned, Books from 2081 unavailable. Other data saved. Try again later."
        invalid.importLegacyGaps(currentYear:2026)
        check(invalid.failedYears.isEmpty && !invalid.error.isEmpty)
        let original = l.books["a"]!.title
        MacStrings.language = "zh-Hans"
        check(jxText("Retry %1$@",2025) == "重试 2025 年" && jxText("Save ↵") == "保存 ↵")
        check(jxText("Copy quote") == "复制引用" && jxText("Clear search") == "清除搜索")
        check(l.books["a"]!.display == original && l.books["a"]!.state == "读过")
        MacStrings.language = "en"
        check(jxText("Retry %1$@",2025) == "Retry 2025" && l.books["a"]!.display == original)
        print("PASS: \(checks) assertions + account, cursor, partial import, cancellation, upgrade, quota guards")
        let folder = ProcessInfo.processInfo.environment["WR_PREVIEWS"]
        if let folder {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let reader = WRReader()
            func capture(_ name:String, width:CGFloat = 906, height:CGFloat = 620, dark:Bool = false) throws {
                let view = NSHostingView(rootView:WRPanel(reader:reader).frame(width:width,height:height))
                view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                view.frame = NSRect(x:0,y:0,width:width,height:height)
                view.layoutSubtreeIfNeeded()
                let bitmap = view.bitmapImageRepForCachingDisplay(in:view.bounds)!
                view.cacheDisplay(in:view.bounds,to:bitmap)
                try bitmap.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:folder).appendingPathComponent((MacStrings.language == "en" ? "" : "zh-") + name + ".png"))
            }
            for lang in ["en","zh-Hans"] {
                MacStrings.language = lang
                reader.configuring = false
                reader.preview(WRLibrary())
                try capture("welcome")
                try capture("narrow",width:796,height:556)
                try capture("welcome-dark",width:796,height:556,dark:true)
                reader.preview(l)
                reader.selected = "a"
                try capture("reading")
                try capture("reading-dark",width:796,height:556,dark:true)
                var partial = l
                partial.pendingYears = ["2025":WRYearGap(fingerprint:930,code:-1102)]
                reader.preview(partial)
                try capture("partial",width:796,height:556)
                try capture("partial-dark",width:796,height:556,dark:true)
                reader.selected = "c"
                try capture("pending",width:796,height:556)
                reader.selected = "a"
                reader.preview(l)
                reader.configuring = true
                try capture("settings")
                try capture("settings-dark",width:796,height:556,dark:true)
            }
            MacStrings.language = "en"
        }
    }
}
