import Foundation
import AppIntents

@main enum QuickTests {
    static func main() async {
        do { try await run() }
        catch { print("FAILED:", error.localizedDescription); exit(1) }
    }

    static func run() async throws {
        var count = 0
        func check(_ ok: Bool, _ title: String) throws {
            guard ok else { throw LocalFailure(title) }
            count += 1
            print("PASS",title)
        }
        func rejected(_ body: () throws -> Void) -> Bool {
            do { try body(); return false } catch { return true }
        }
        let fm = FileManager.default
        let base = URL(fileURLWithPath: ProcessInfo.processInfo.environment["JX_ACCEPT_CONTAINER"]!)
        let store = try LocalStore.open()
        try check(store.root.path.hasPrefix(base.path), "isolated container")
        let link = "https://example.com/walk?a=1&b=2#notes"
        let original = "周末带爸爸去\n  再散个步。"
        var home = PhoneDraft()
        home.edit(original)
        try home.persist(in: store)
        let photo = ItemPart(id: ShareImport.newPartID(), kind:"image", position:0, filename:"书页.png", mime:"image/png")
        let bytes = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let folder = PhoneDraft.directory(store)
        try bytes.write(to: folder.appendingPathComponent(photo.id))
        home.parts = [photo]
        try home.persist(in: store)
        let baseline = try Data(contentsOf: PhoneDraft.index(store))
        func runAction(_ value: String?, repeatItem: Bool = false) async throws {
            let intent = SaveContentIntent()
            intent.content = value
            intent.allowDuplicate = repeatItem
            _ = try await intent.perform()
        }
        for bad in [nil,"   \n",String(repeating:"字",count:70000)] as [String?] {
            var failed = false
            do { try await runAction(bad) } catch { failed = true }
            try check(try failed && store.records().isEmpty, "reject missing, blank or oversized input without publication")
        }
        // A damaged pointer must never divert an external save to the local inbox.
        let config = base.appendingPathComponent("Pairing")
        try fm.createDirectory(at:config,withIntermediateDirectories:true)
        let pointer = config.appendingPathComponent("connection.json")
        try Data("invalid".utf8).write(to:pointer)
        var refused = false
        do { try await runAction(link) } catch { refused = true }
        try check(try refused && store.records().isEmpty, "unreadable pairing pointer fails closed")
        let identity = LibraryIdentity(libraryId: UUID().uuidString, serverInstanceId: UUID().uuidString)
        let reference: [String:Any] = ["account": UUID().uuidString, "storage": "device",
            "address":"https://example.invalid","identity":["libraryId":identity.libraryId, "serverInstanceId": identity.serverInstanceId]]
        try JSONSerialization.data(withJSONObject:reference).write(to:pointer)
        try await runAction(link)
        let bound = try LocalStore.boundStore(for:identity,in:base)
        try check(try bound.records().count == 1 && store.records().isEmpty, "bound capture without credentials or network")
        try fm.removeItem(at:pointer)
        try await runAction(link)
        let records = try store.records()
        try check(records.count == 1 && records.first?.source == QuickCapture.shortcutSource, "real perform() saves one own record")
        let parts = try store.itemManifest(records[0])
        try check(parts.count == 1 && parts.first?.url == link, "bare URL retained with parameters and fragment")
        try check(try Data(contentsOf: PhoneDraft.index(store)) == baseline && PhoneDraft.read(from: store) == home, "shortcut never modifies home draft or its IDs")
        try check(try Data(contentsOf: folder.appendingPathComponent(photo.id)) == bytes, "draft original untouched")
        try await runAction(link)
        try check(try store.records().count == 1, "repeated shortcut suppressed")
        try await runAction(link, repeatItem: true)
        try check(try store.records().count == 2, "explicit repeated capture")
        let mixed = "  周六见。\n" + link + "\n\nhttps://developer.apple.com/  "
        try await runAction(mixed)
        let rich = try store.records().first { row in try store.itemManifest(row).first?.text == mixed }!
        let values = try store.itemManifest(rich)
        try check(values.map(\.kind) == ["text","link","link"] && values[1].url == link, "mixed input, whitespace and two URLs")
        try check(PhoneDraft.addresses(in: "mailto:name@host.example file:///tmp/text javascript:text https://a:b@server.com").isEmpty, "no non-web or embedded credentials as links")
        let plain = " \n  你好，今天  \n明天。 \n"
        try await runAction(plain)
        try check(try store.records().contains { try store.itemManifest($0).first?.text?.utf8.elementsEqual(plain.utf8) == true }, "plain clipboard stays verbatim")
        var same = PhoneDraft()
        same.edit(link)
        try check(try QuickCapture.save(same, in:store).duplicate, "consistent deduplication across both sources")
        let other = try LocalStore(root:base.appendingPathComponent("another-library"))
        try check(try !QuickCapture.shortcut(link,store:other).duplicate, "library-scoped deduplication")
        let imagePath = folder.appendingPathComponent(photo.id)
        try fm.removeItem(at:imagePath)
        let oldCount = try store.records().count
        let failedHome = rejected { _ = try QuickCapture.save(home,in:store) }
        try check(try failedHome && store.records().count == oldCount && PhoneDraft.read(from:store) == home, "failed home save retains draft for retry")
        try bytes.write(to:imagePath)
        let receipt = try QuickCapture.save(home,in:store)
        var copied = home
        copied.id = ShareImport.newPartID()
        try check(try QuickCapture.save(copied,in:store).duplicate, "same text and image are duplicates")
        try check(!receipt.duplicate && !store.readyToSync(receipt.record) && store.pending(receipt.record), "atomic undo window prevents early sync")
        try PhoneDraft.clear(in:store)
        var newer = PhoneDraft()
        newer.edit("新的草稿")
        try newer.persist(in: store)
        try QuickCapture.undo(receipt.record, draft:home, in:store)
        try check(try !store.records().contains(receipt.record) && PhoneDraft.read(from:store) == newer, "undo preserves newer draft")
        let returned = try QuickCapture.switchDraft(in:store)
        try check(try returned == home && Data(contentsOf:folder.appendingPathComponent(photo.id)) == bytes, "undo brings back exact text and original image")
        try check(try QuickCapture.switchDraft(in:store) == newer, "switch back to the newer draft")
        try PhoneDraft.clear(in:store)
        _ = try QuickCapture.switchDraft(in:store)
        let fixed = try QuickCapture.save(home,in:store)
        try check(!fixed.duplicate, "undo has no phantom duplicate")
        try check(try PhoneDraft.read(from:store) == nil, "crash reconciliation after durable publication")
        try JSONEncoder().encode(Date.distantPast).write(to:store.file(fixed.record,".undo-until"))
        try check(store.readyToSync(fixed.record) && rejected { try QuickCapture.undo(fixed.record,draft:home,in:store) }, "after hold, eligible for sync and no undo")
        var long = PhoneDraft()
        long.edit(mixed)
        try long.persist(in:store)
        let restored = try PhoneDraft.read(from:store)!
        try check(restored == long, "derived links keep stable IDs across launch")
        let saved = try QuickCapture.save(restored,in:store,allowDuplicate:true)
        try check(try store.itemManifest(saved.record).first?.text == mixed && PhoneDraft.read(from:store) == nil, "mixed capture crash reconciliation")
        let race = try LocalStore(root:base.appendingPathComponent("race"))
        let winners = try await withThrowingTaskGroup(of:Bool.self) { group in
            for _ in 0..<8 {
                group.addTask { try !QuickCapture.shortcut("同一个手势",store:race).duplicate }
            }
            var n = 0
            for try await success in group where success { n += 1 }
            return n
        }
        try check(try winners == 1 && race.records().count == 1, "concurrent runs publish once")
        let recent = race.root.appendingPathComponent(".phone-recent.json")
        guard var entries = try JSONSerialization.jsonObject(with: Data(contentsOf:recent)) as? [[String:Any]], entries.count == 1
            else { throw LocalFailure("missing recent index") }
        entries[0]["date"] = Date().addingTimeInterval(-31).timeIntervalSinceReferenceDate
        try JSONSerialization.data(withJSONObject:entries).write(to:recent)
        try check(try !QuickCapture.shortcut("同一个手势",store:race).duplicate && race.records().count == 2, "identical capture allowed after 30s")
        try check(PhoneDraft.addresses(in: "看这里：" + link + "。") == [link], "exclude Chinese sentence punctuation from link")
        var protected = PhoneDraft()
        protected.edit("另一份草稿不能覆盖我")
        try protected.persist(in:race)
        let returnedDir = QuickCapture.returned(race)
        try fm.createDirectory(at:returnedDir,withIntermediateDirectories:false)
        let broken = returnedDir.appendingPathComponent("draft.json")
        try Data("invalid".utf8).write(to:broken)
        let failedSwitch = rejected { _ = try QuickCapture.switchDraft(in:race) }
        try check(try failedSwitch && PhoneDraft.read(from:race) == protected && Data(contentsOf:broken) == Data("invalid".utf8),
                  "failed switch preserves both draft folders")
        var annotated = PhoneDraft()
        annotated.edit("准备周六去\n" + link)
        let annotatedItem = try QuickCapture.save(annotated,in:store)
        try check(try !annotatedItem.duplicate && store.itemManifest(annotatedItem.record).map(\.kind) == ["text","link"], "new note with same URL stays a separate item")
        try store.acknowledge(annotatedItem.record,"commit")
        let sentUndo = rejected { try QuickCapture.undo(annotatedItem.record,draft:annotated,in:store) }
        try check(try sentUndo && store.records().contains(annotatedItem.record), "acknowledged item kept despite active undo hold")
        print("QUICK_CAPTURE_OK",count)
    }
}
