import AppKit

// No network by default. Pass an explicit public video URL to exercise real
// redirection, a new capture, and re-indexing an existing record on launch.
enum DouyinAcceptance {
    @MainActor static func main() throws {
        var result: Result<Void,Error>?
        Task { @MainActor in
            do { try await check(); result = .success(()) }
            catch { result = .failure(error) }
        }
        let deadline = Date().addingTimeInterval(90)
        while result == nil && Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        guard let result else { throw LocalFailure("Timed out during offscreen checks") }
        try result.get()
    }

    @MainActor static func check() async throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LocalStore(root: root)
        var checks = 0
        func expect(_ value: Bool, _ name: String) throws {
            guard value else { throw LocalFailure("Failed: " + name) }
            checks += 1
        }
        let short = URL(string: "https://v.douyin.com/Test_1-a/?ignore=1")!
        let id = "7100000000000000001"
        let direct = URL(string: "https://www.douyin.com/video/\(id)?track=1")!
        try expect(DouyinPage.target(short)?.url.absoluteString == "https://v.douyin.com/Test_1-a/", "short code")
        try expect(DouyinPage.target(direct) == .video(id), "long video link")
        try expect(DouyinPage.target(URL(string:"https://www.douyin.com/?modal_id=\(id)")!) == .video(id), "modal link")
        try expect(DouyinPage.target(URL(string:"https://www.iesdouyin.com/share/video/\(id)/?source=test")!) == .video(id), "mobile share")
        for raw in ["https://v.douyin.com.bad.test/a", "https://bad@v.douyin.com/a",
                    "https://v.douyin.com:8080/a", "https://www.douyin.com/note/\(id)",
                    "http://v.douyin.com/1", "https://www.douyin.com/video/abc",
                    "https://www.douyin.com/?modal_id=\(id)&modal_id=\(id)",
                    "https://v.douyin.com/a/b", "https://v.douyin.com/a%2Fb", "https://www.douyin.com/user/a"] {
            try expect(DouyinPage.target(URL(string: raw)!) == nil, "reject \(raw)")
        }

        let fixture = #"""
        <title>登录抖音</title><script nonce="ok"> window._ROUTER_DATA = {
          "loaderData":{"video_(id)\u002Fpage":{"itemId":"7100000000000000001",
            "videoInfoRes":{"status_code":0,"item_list":[
              {"aweme_id":"7100000000000000002","desc":"其他推荐","video":{}},
              {"aweme_id":"7100000000000000001","create_time":1798026939,
               "desc":"旅行记：周末在山里寻找星星 周末在山里寻找星星\n穿过树林后到达山顶。 #观星 #露营",
               "author":{"nickname":"山里的小鹿"},"video":{"duration":121341,"play_addr":"not stored"}}
            ]}}}};</script>
        """#
        let page = try DouyinPage.parse(Data(fixture.utf8),id:id)
        try expect(page.sections.title == "旅行记：周末在山里寻找星星" && page.author == "山里的小鹿", "resolve exact item and title")
        try expect(page.sections.body.contains("山顶") && page.duration == "2:01" && page.published != nil, "body and duration")
        try expect(page.description.contains("星星 周末") && !page.description.contains("其他推荐"), "retain source wording")
        for html in ["<title>安全验证</title>", "<script>window._ROUTER_DATA={bad}</script>",
                     fixture.replacingOccurrences(of:"\"status_code\":0", with:"\"status_code\":2"),
                     fixture.replacingOccurrences(of:id,with:"7100000000000000003"),
                     fixture.replacingOccurrences(of:"\"video\":{\"duration\"", with:"\"images\":[{}],\"video\":{\"duration\"")] {
            do { _ = try DouyinPage.parse(Data(html.utf8), id:id); throw LocalFailure("accepted non-video") }
            catch is DouyinIssue { checks += 1 }
        }
        do { _ = try DouyinPage.parse(Data(count:DouyinPage.limit+1),id:id); throw LocalFailure("oversize") }
        catch DouyinIssue.tooLarge { checks += 1 }

        let part = ItemPart(id:UUID().uuidString, kind:"link", position:0, url:short.absoluteString)
        let row = try store.item([.init(part:part,file:nil)],source:"Mac 速记")
        let original = try Data(contentsOf:store.file(row,"commit.json"))
        var state = try TimelineState.read(store,row.id)
        state.assign(.plan)
        state.starred = true
        try state.save(store,row.id)
        let link = IndexedLink.links(store,row)[0]
        let index = LinkIndex()
        let pending = try LocalSearch.search(store,query:"")[0]
        try expect(pending.summary == "Douyin link" && pending.caption.contains("Link saved"), "pending does not masquerade as video")
        await index.load(link) { _ in throw DouyinIssue.unavailable }
        let detail = RecordDetailView(record:row,store:store)
        let editor = detail.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first!
        let buttons = detail.subviews.compactMap { $0 as? NSButton }
        let retry = buttons.first { $0.title == "Retry" }!
        try expect(editor.string.contains(short.absoluteString) && !retry.isHidden, "retry keeps original URL")
        await index.load(link) { .init(url:$0.url, video:page) }
        try expect(editor.string.contains("山顶") && editor.string.contains(page.author) && editor.string.contains("2:01"), "detail refresh")
        try expect(retry.isHidden && buttons.contains { $0.title == "Open video" && $0.toolTip == short.absoluteString }, "open original")
        try expect(buttons.contains { $0.title == "Copy link" && !$0.isHidden }, "copy original")
        await index.load(link) { _ in throw DouyinIssue.missing }
        let reopened = try LocalStore(root:root)
        let hit = try LocalSearch.search(reopened,query:"")[0]
        try expect(hit.kindLabel == "Douyin video" && hit.summary == page.sections.title, "offline title")
        try expect(hit.starred && hit.category == .plan && hit.caption.contains(page.author), "manual choices")
        for query in ["Douyin video", "观星", "山顶", id, page.author, page.sections.title, short.absoluteString] {
            try expect(try LocalSearch.search(reopened,query:query,type:"link").first?.partID == part.id, "search \(query)")
        }
        try expect(try Data(contentsOf:store.file(row,"commit.json")) == original, "immutable manifest")
        try expect(try !String(contentsOf:link.file,encoding:.utf8).contains("not stored"), "no stream address stored")
        let text = ItemPart(id:UUID().uuidString,kind:"text",position:1,text:"我想去的地方")
        let other = ItemPart(id:UUID().uuidString,kind:"link",position:2,url:"https://example.org/")
        let mixed = try store.item([part,text,other].map { .init(part:$0,file:nil) },source:"Mac 速记")
        let links = IndexedLink.links(store,mixed)
        try expect(links.count == 1 && links[0].partID == part.id, "ignore other sites")
        await index.load(links[0]) { .init(url:$0.url,video:page) }
        try expect(try LocalSearch.search(store,query:"我想去")[0].summary == text.text, "note takes precedence")
        let mixedView = RecordDetailView(record:mixed,store:store,highlightPartID:part.id)
        let mixedEditor = mixedView.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first!
        let table = mixedView.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTableView }.first!
        try expect(mixedEditor.string.contains(text.text!) && mixedEditor.string.contains(page.author), "note and video")
        mixedEditor.setSelectedRange((mixedEditor.string as NSString).range(of:text.text!))
        try expect(mixedView.citationMarkdown() == nil,"never quote a private note")
        mixedEditor.setSelectedRange((mixedEditor.string as NSString).range(of:"山顶"))
        let md = mixedView.citationMarkdown() ?? ""
        try expect(md.contains("> 山顶") && md.contains(page.author) && md.contains("Douyin caption") && !md.contains(text.text!),"selected caption only")
        table.selectRowIndexes(IndexSet(integer:1),byExtendingSelection:false)
        try expect(mixedView.citationMarkdown() == nil,"clear quote on link change")
        try expect(mixedEditor.string.contains("example.org") && !mixedEditor.string.contains(page.author), "switch link")
        let legacy = try store.link(direct,source:"test")
        let old = IndexedLink.links(store,legacy)[0]
        await index.load(old) { .init(url:$0.url,video:page) }
        try expect(try LocalSearch.search(store,query:"山顶").count == 3, "legacy and new")
        try expect(try LocalSearch.search(store,query:"").first { $0.id == legacy.id }?.summary == page.sections.title, "long URL replaced")
        let mismatched = IndexedLink.Entry(url:short,video:page)
        try JSONEncoder().encode(mismatched).write(to:old.file)
        try expect(old.entry == nil, "ignore mismatched cache")
        try expect(NSApp.windows.allSatisfy { !$0.isVisible }, "offscreen")
        print("DOUYIN_OK",checks)

        if let raw = CommandLine.arguments.dropFirst().first, let url = URL(string:raw) {
            let live = try LocalStore(root:root.appendingPathComponent("sample"))
            let livePart = ItemPart(id:UUID().uuidString,kind:"link",position:0,url:raw)
            let new = try live.item([.init(part:livePart,file:nil)],source:"Mac 速记")
            await index.index(live,record:new)
            guard let result = IndexedLink.links(live,new).first?.entry, let video = result.video else {
                throw LocalFailure(IndexedLink.links(live,new).first?.entry?.issue ?? "no preview")
            }
            let previous = try live.link(url,source:"test")
            try expect(IndexedLink.links(live,previous).first?.entry == nil, "older links wait for a reader action")
            await index.index(live,record:previous)
            let results = try LocalSearch.search(live,query:video.author)
            try expect(results.count == 2 && results.allSatisfy { $0.summary == video.sections.title }, "explicit load of a saved link")
            try expect(IndexedLink.links(live,previous).first?.entry?.video?.id == video.id, "same video")
            print("LIVE_OK", video.id, video.sections.title, video.author, video.duration ?? "")
        }
    }
}
