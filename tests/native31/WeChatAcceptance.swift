import AppKit

// No production data or network needed. When passed a saved public page, also
// run the same list, body and relaunch assertions with its extracted fields.
enum WeChatAcceptance {
    // Animated AppKit scrolling can stop the Swift async-main run loop.
    // Drive it until the last assertion has actually completed.
    @MainActor static func main() throws {
        var result: Result<Void,Error>?
        Task { @MainActor in
            do { try await runChecks(); result = .success(()) }
            catch { result = .failure(error) }
        }
        let deadline = Date().addingTimeInterval(60)
        while result == nil && Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        guard let result else { throw LocalFailure("Timed out during offscreen checks") }
        try result.get()
    }

    @MainActor static func runChecks() async throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LocalStore(root: root)
        var checks = 0
        func expect(_ value: Bool, _ name: String) throws {
            guard value else { throw LocalFailure("Failed: " + name) }
            checks += 1
        }
        let url = URL(string: "https://mp.weixin.qq.com/s/Test_A-1")!
        for raw in ["https://mp.weixin.qq.com.bad.test/s/a", "https://bad@mp.weixin.qq.com/s/a",
                    "https://mp.weixin.qq.com:4434/s/a","https://mp.weixin.qq.com/s?__biz=a",
                    "https://mp.weixin.qq.com/mp/verify","http://mp.weixin.qq.com/s/test"] {
            try expect(WeChatPage.identity(URL(string: raw)!) == nil, "reject invalid article")
        }
        try expect(WeChatPage.matches(URL(string:url.absoluteString+"?scene=1")!, original:url), "same identity")
        try expect(!WeChatPage.matches(URL(string:"https://mp.weixin.qq.com/s/Test_A-2")!, original:url), "wrong article")
        try expect(WeChatPage.identity(URL(string:"https://mp.weixin.qq.com/s?__biz=a&mid=2&idx=3&sn=b")!) != nil, "long link")
        let short = try WeChatPage.parse(Data("<h1 id='activity-name'>Weather</h1><div id='js_content'>携伞。</div>".utf8))
        try expect(short.body == "携伞。", "short original preserved")
        for (html, issue) in [("<div id='js_content'>请先登录</div>", WeChatIssue.verification),
                             ("<div id='js_content'>Sign in to continue</div>", .verification),("<div id='js_verify'>环境异常</div>",WeChatIssue.verification),
                              ("<p class='weui-msg__title'>该内容已被发布者删除</p>", .unavailable),
                              ("<title>微信公众平台</title>", .missing)] {
            do { _ = try WeChatPage.parse(Data(html.utf8)); throw LocalFailure("accepted interstitial") }
            catch let found as WeChatIssue { try expect(found == issue, "issue type") }
        }
        do { _ = try WeChatPage.parse(Data(count:WeChatPage.limit+1)); throw LocalFailure("accepted oversize page") }
        catch WeChatIssue.tooLarge { checks += 1 }
        let fixture = """
        <h1 id="activity-name">雨天 &amp; 晴天</h1><a id="js_name">岛屿日记</a>
        <div id="js_content" style="visibility:hidden"><p>走到海边的那天，放晴以后还能看到月亮。</p>
        <script>bad()</script><p>路过了一艘大船。</p></div>
        """
        let parsed = try WeChatPage.parse(Data(fixture.utf8))
        try expect(parsed.title == "雨天 & 晴天" && parsed.account == "岛屿日记", "title, entity, account")
        try expect(!parsed.body.contains("bad") && parsed.body.contains("。\n路过"), "paragraphs, script exclusion")
        let page: WeChatArticle
        if CommandLine.arguments.count > 1 {
            page = try WeChatPage.parse(Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        } else { page = parsed }
        let part = ItemPart(id: UUID().uuidString, kind:"link", position:0, url:url.absoluteString)
        let row = try store.item([ItemPartDraft(part:part,file:nil)], source:"Mac 速记")
        let original = try Data(contentsOf:store.file(row, "commit.json"))
        let link = IndexedLink.links(store,row)[0]
        let index = LinkIndex()
        var state = try TimelineState.read(store,row.id)
        state.assign(.plan)
        state.starred = true
        try state.save(store,row.id)
        await index.load(link) { _ in throw WeChatIssue.verification }
        let waiting = try LocalSearch.search(store,query:"")[0]
        try expect(waiting.caption.contains("verification") && !waiting.summary.contains("https"), "verification not saved as title")
        let detail = RecordDetailView(record: row, store: store)
        let editor = detail.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first
        let retry = detail.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Retry" }
        try expect(retry?.isHidden == false, "retry visible")
        await index.load(link) { .init(url: $0.url, article: page) }
        try expect(editor?.string.contains(page.body) == true && retry?.isHidden == true, "open detail refreshes")
        await index.load(link) { _ in throw LocalFailure("must not replace good page") }
        let reopened = try LocalStore(root:root)
        let win = NSWindow(contentRect: NSRect(x:0,y:0,width:560,height:632),
                           styleMask:[.titled,.resizable],backing:.buffered,defer:false)
        win.isReleasedWhenClosed = false
        win.contentView = detail
        win.setContentSize(NSSize(width:560,height:632))
        detail.layoutSubtreeIfNeeded()
        let preview = detail.subviews.first { $0.accessibilityIdentifier() == "detail-preview" }
        let copy = detail.subviews.first { $0.accessibilityIdentifier() == "detail-copy-link" }
        let files = detail.subviews.compactMap { $0 as? NSScrollView }.first { $0.documentView is NSTableView }
        let firstHeight = editor?.enclosingScrollView?.frame.height ?? 0
        try expect(firstHeight >= 500 && preview?.isHidden == true && files?.isHidden == true, "no attachment placeholder for single article")
        try expect(editor?.string.hasPrefix(page.title) == true && editor?.string.contains(url.absoluteString) == false,
                   "reading header without a raw link")
        try expect(copy?.isHidden == false && copy?.toolTip == url.absoluteString, "original URL available")
        win.setContentSize(NSSize(width:700,height:812))
        detail.layoutSubtreeIfNeeded()
        try expect(editor?.enclosingScrollView?.frame.height == firstHeight + 180, "window height goes to article")
        let grow = detail.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier()=="detail-larger" }
        let size = (editor?.textStorage?.attributes(at:(editor?.string.utf16.count ?? 1)-1,effectiveRange:nil)[.font] as? NSFont)?.pointSize
        grow?.performClick(nil)
        let newSize = (editor?.textStorage?.attributes(at:(editor?.string.utf16.count ?? 1)-1,effectiveRange:nil)[.font] as? NSFont)?.pointSize
        try expect(newSize == (size ?? 0) + 1 && editor?.string.contains(page.body) == true, "zoom preserves text")
        try expect(NSApp.windows.allSatisfy { !$0.isVisible }, "all checks offscreen")
        // Long text, independent of the attached file. Send events only to
        // offscreen views. Never post keys or mouse events into the system.
        let longRow = try store.link(URL(string:"https://mp.weixin.qq.com/s/Long-Test")!, source:"test")
        let longPage = WeChatArticle(title:"长文阅读", account:"测试", body:
            (1...140).map { "第\($0)段。这段文字用于检查滚动、字号和定位。" }.joined(separator:"\n"))
        let longLink = IndexedLink.links(store,longRow)[0]
        await index.load(longLink) { .init(url: $0.url, article: longPage) }
        let session = ReadingSession()
        func mount(_ term: String = "") -> (RecordDetailView,NSTextView) {
            let view = RecordDetailView(record:longRow, store:store, searchTerm:term, reading:session)
            win.contentView = view
            win.setContentSize(NSSize(width:680,height:690))
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            return (view,view.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first!)
        }
        let (reader,body) = mount()
        let scroll = body.enclosingScrollView!
        try expect(!scroll.hasVerticalScroller && scroll.contentSize.width == 680 && body.textContainerInset.width == 20, "no scrollbar or reserved gutter")
        win.setContentSize(NSSize(width:520,height:430))
        reader.layoutSubtreeIfNeeded()
        try expect(body.visibleRect.minY < 1, "shrinking the window keeps the article at the top")
        win.setContentSize(NSSize(width:680,height:690))
        reader.layoutSubtreeIfNeeded()
        // Finish the pending resize and top-position restoration before the
        // first synthetic scroll, as in an interactive window after layout.
        try await Task.sleep(for:.milliseconds(110))
        reader.layoutSubtreeIfNeeded()
        let wheel = CGEvent(scrollWheelEvent2Source:nil, units:.line, wheelCount:1, wheel1:-5, wheel2:0, wheel3:0)!
        scroll.scrollWheel(with:NSEvent(cgEvent:wheel)!)
        try await Task.sleep(for:.milliseconds(260))
        try expect(body.visibleRect.minY > 0, "mouse wheel")
        let prior = body.visibleRect.minY
        let track = CGEvent(scrollWheelEvent2Source:nil, units:.pixel, wheelCount:1, wheel1:-150, wheel2:0, wheel3:0)!
        scroll.scrollWheel(with:NSEvent(cgEvent:track)!)
        try await Task.sleep(for:.milliseconds(260))
        try expect(body.visibleRect.minY > prior, "pixel scrolling")
        let space = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,
            windowNumber:win.windowNumber,context:nil,characters:" ",charactersIgnoringModifiers:" ",isARepeat:false,keyCode:49)!
        let beforePage = body.visibleRect.minY
        body.keyDown(with:space)
        try await Task.sleep(for:.milliseconds(260))
        try expect(body.visibleRect.minY > beforePage, "space pages through article")
        let goTop = reader.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier()=="detail-top" }
        try expect(goTop?.isHidden == false && goTop?.title == longPage.title, "sticky title")
        let beforeReturn = body.visibleRect.minY
        let (resumed,mainText) = mount()
        try await Task.sleep(for:.milliseconds(90))
        print("return", beforeReturn, mainText.visibleRect.minY)
        try expect(abs(mainText.visibleRect.minY - beforeReturn) < 3, "resume at prior text")
        let up = resumed.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier()=="detail-top" }
        up?.performClick(nil)
        try await Task.sleep(for:.milliseconds(250))
        try expect(mainText.visibleRect.minY < 1 && up?.isHidden == true, "return to top")
        let (foundView,foundText) = mount("第99段")
        try await Task.sleep(for:.milliseconds(260))
        try expect((foundText.string as NSString).substring(with:foundText.selectedRange()) == "第99段" && foundText.visibleRect.minY > 500, "locate matching text")
        let quote = foundView.citationMarkdown() ?? ""
        try expect(quote.hasPrefix("> 第99段\n\n") && quote.contains("[长文阅读](<https://mp.weixin.qq.com/s/Long-Test>)") &&
                   quote.contains("测试") && quote.contains(RecordLabels.localTime(longRow.capturedAt)), "selected source with date")
        let privateBoard = NSPasteboard.withUniqueName()
        defer { privateBoard.releaseGlobally() }
        try expect(SourceCitation.write(quote,to:privateBoard) && privateBoard.string(forType:.string) == quote, "isolated Markdown copy")
        foundText.selectAll(nil)
        try expect(foundView.citationMarkdown() == nil, "reject header mixed into quote")
        let escaped = SourceCitation.markdown("🍂\n![[embed]]",title:"[page]",metadata:[]) ?? ""
        try expect(escaped.contains("> 🍂\n> \\!\\[\\[embed\\]\\]") && !escaped.contains("[page]"), "escape embedded markup")
        let list = QuickFindView(store:store)
        let timeline = TimelineWindow(timeline:list)
        try await Task.sleep(for:.milliseconds(300))
        let table = list.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTableView }.first!
        try expect(table.numberOfRows == 2, "timeline loaded")
        table.selectRowIndexes(IndexSet(integer:1),byExtendingSelection:false)
        try await Task.sleep(for:.milliseconds(10))
        let recent = try store.thought("临时记录")
        NotificationCenter.default.post(name:Notification.Name("JXTimelineRefresh"), object:nil)
        try await Task.sleep(for:.milliseconds(300))
        try expect(table.selectedRow == 2 && table.numberOfRows == 3 && !timeline.isVisible, "selection follows record after refresh")
        func control(_ id:String) -> NSView {
            list.subviews.first { $0.accessibilityIdentifier() == id }!
        }
        let q = control("find-query") as! NSSearchField
        let open = control("find-open") as! NSButton
        let clear = control("timeline-clear") as! NSButton
        let message = control("timeline-receipt") as! NSTextField
        let stars = control("find-starred") as! NSButton
        q.stringValue = "第99段"
        list.controlTextDidChange(Notification(name:NSControl.textDidChangeNotification,object:q))
        list.didCapture(recent,in:store)
        try await Task.sleep(for:.milliseconds(300))
        try expect(!open.isEnabled && table.numberOfRows == 1 && clear.title == "Clear search" &&
                   message.stringValue == "Saved · Outside this search", "search-only receipt and no stale open")
        stars.performClick(nil)
        try await Task.sleep(for:.milliseconds(300))
        try expect(clear.title == "Clear both" && !message.isHidden, "combined receipt")
        q.stringValue = ""
        list.controlTextDidChange(Notification(name:NSControl.textDidChangeNotification,object:q))
        try await Task.sleep(for:.milliseconds(500))
        try expect(clear.title == "Clear filters" && message.stringValue == "Saved · Hidden by filters", "filters-only receipt")
        clear.performClick(nil)
        try await Task.sleep(for:.milliseconds(300))
        try expect(message.isHidden && table.numberOfRows == 3 && stars.state == .off, "one click shows latest capture")
        table.selectRowIndexes(IndexSet(integer:0),byExtendingSelection:false)
        try expect(open.isEnabled, "highlight enables open")
        let changed = WeChatArticle(title:longPage.title,account:longPage.account,body:"updated")
        foundText.setSelectedRange((foundText.string as NSString).range(of:"第99段"))
        try JSONEncoder().encode(IndexedLink.Entry(url:longLink.url,article:changed)).write(to:longLink.file)
        try expect(foundView.citationMarkdown() == nil, "reject a stale page")
        try JSONEncoder().encode(IndexedLink.Entry(url:longLink.url,article:longPage)).write(to:longLink.file)
        let hit = try LocalSearch.search(reopened, query:"").first { $0.id == row.id }!
        try expect(hit.summary == page.title && hit.kindLabel == "WeChat article", "timeline title")
        try expect(hit.caption.contains(page.account) && hit.starred && hit.category == .plan, "caption, manual state")
        try expect(try LocalSearch.search(reopened,query:page.title).first?.id == row.id, "title search")
        try expect(try LocalSearch.search(reopened,query:page.account).first?.id == row.id, "account search")
        let needle = String(page.body.suffix(7))
        try expect(try LocalSearch.search(reopened,query:needle,type:"link").first?.partID == part.id, "search body, target part")
        try expect(try LocalSearch.search(reopened,query:url.absoluteString).first?.id == row.id, "URL search")
        try expect(try Data(contentsOf:store.file(row,"commit.json")) == original, "original unchanged")
        let text = ItemPart(id:UUID().uuidString,kind:"text",position:1,text:"我写的备注")
        let mixed = try store.item([.init(part:part,file:nil),.init(part:text,file:nil)],source:"Mac 速记")
        await index.load(IndexedLink.links(store,mixed)[0]) { .init(url: $0.url, article: page) }
        try expect(try LocalSearch.search(store, query:"备注")[0].summary == "我写的备注", "user note preserved")
        let legacy = try store.link(url,source:"test")
        await index.load(IndexedLink.links(store,legacy)[0]) { .init(url: $0.url, article: page) }
        try expect(try LocalSearch.search(store,query:needle).count == 3, "legacy, mixed and plain records")
        let articleHit = SearchHit(id: row.id, kind: "link", source: "test", capturedAt: "",
            summary: "Tides", evidence: ["Saved article · " + String(repeating: "沿河岸", count: 12) + "低潮时分"])
        try expect(String(articleHit.preview(matching: "低潮").characters.prefix(12)).contains("低潮"), "narrow row keeps match")
        let other = try store.link(URL(string:"https://example.org/")!,source:"test")
        try expect(IndexedLink.links(store,other).isEmpty, "other sites untouched")
        print("WECHAT_OK", checks, hit.summary, page.account, page.body.count)
    }
}
