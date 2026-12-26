import Foundation

private final class EmptyVault: PersonalKeyStore {
    func read() throws -> String? { nil }
    func replace(_ input: String) throws { fatalError("Unexpected key write") }
    func remove() throws { fatalError("Unexpected key removal") }
}

private final class Calls { var visits = 0 }

@main enum MigrationTests {
    @MainActor static func main() async throws {
        let source = try LocalStore.open()
        let root = source.root.deletingLastPathComponent()
        precondition(source.root.path.hasPrefix(ProcessInfo.processInfo.environment["JX_ACCEPT_CONTAINER"]!))
        let api = PersonalGPT(vault: EmptyVault(), transport: { _ in fatalError("Unexpected model request") })
        let mind = ThinkingSession(root: source.root, api: api)
        var total = 0
        func expect(_ condition: Bool, _ label: String) throws {
            guard condition else { throw LocalFailure("Check failed: " + label) }
            total += 1
            print("PASS", label)
            fflush(stdout)
        }
        func rejects(_ label: String, _ action: () throws -> Void) throws {
            do { try action() } catch { try expect(true, label); return }
            throw LocalFailure("Expected refusal: " + label)
        }
        func library(_ name: String) throws -> LocalStore { try LocalStore(root: root.appendingPathComponent(name)) }
        func save(_ text: String) throws -> LibraryRow {
            var draft = PhoneDraft()
            draft.edit(text)
            return LibraryRow(record: try draft.commit(to: source), store: source)
        }
        func read(_ r: LibraryRow, in store: LocalStore? = nil) -> LibraryRow {
            LibraryRow(record: r.record, store: store ?? source)
        }
        func manifest(_ row: LibraryRow, _ store: LocalStore) throws -> Data {
            try Data(contentsOf: store.file(row.record, "commit.json"))
        }
        let text = ItemPart(id: ShareImport.newPartID(), kind: "text", position: 0, text: "Library day\nhttps://example.org/river")
        let photo = ItemPart(id: ShareImport.newPartID(), kind: "image", position: 1, filename: "scan.png", mime: "image/png")
        let image = URL(fileURLWithPath: CommandLine.arguments[1])
        let imageRecord = try ShareImport.save([.init(part: text, file: nil), .init(part: photo, file: image)], note: "", store: source)
        let mixed = LibraryRow(record: imageRecord, store: source)
        let multi = try save("Both chapters\nhttps://mp.weixin.qq.com/s/one\nhttps://mp.weixin.qq.com/s/two")
        let old = try save("Old library\nhttps://example.org/old")
        let ambiguous = try save("https://example.org/one\nhttps://example.org/two")
        let broken = try save("https://example.org/broken")
        let rows = [mixed, multi, old, ambiguous, broken]
        let before = try rows.map { try manifest($0, source) }
        mind.sync(rows.map(\.note))
        let calls = Calls()
        let fixture = SourceReader(download: { url in
            calls.visits += 1
            if url.host == "example.org" { return (Data("Open on Sunday by the river.".utf8), url, "text/plain") }
            return (Data("<div id='js_verify'>环境异常</div>".utf8), url, "text/html")
        })
        try expect(mind.startSources([multi], store: source, analyze: false, vision: false, keep: false,
                                     linksOnly: true, reader: fixture, refresh: {}), "two-link run")
        await mind.sourceWork?.value
        let blocked = read(multi)
        try expect(blocked.importLinks.count == 2 && calls.visits == 2, "two separate verification gates")
        let one = blocked.linkFiles[0], two = blocked.linkFiles[1]
        try rejects("ambiguous paste needs a target") {
            try mind.addSourceText("Unassigned", to: blocked, store: source)
        }
        try mind.addSourceText("First chapter · 松林", to: blocked, store: source, sourceID: one.id)
        let first = read(multi)
        try expect(first.importLinks.map(\.id) == [two.id] && first.copy.problems?[two.id] == .verification,
                   "adding one chapter keeps the other gate")
        try expect(first.sourceLabel.contains("1 of 2") && first.copy.errors.count == 1, "honest partial count")
        try expect(mind.state.sourceRun?.completed == 0 && mind.state.sourceRun?.manual == [multi.id],
                   "incomplete batch stays open")
        try rejects("stale editor cannot overwrite a newer addition") {
            try mind.addSourceText("Stale", to: blocked, store: source, sourceID: one.id)
        }
        try expect(!mind.startSources([first], store: source, analyze: false, vision: false, keep: false,
                                      linksOnly: true, reader: fixture, refresh: {}), "no visit to protected links")
        try mind.addSourceText("Second chapter", to: first, store: source, sourceID: two.id)
        try expect(read(multi).copy.warning == nil && mind.state.sourceRun?.completed == 1, "last repair resolves once")
        try expect(mind.startSources([read(multi)], store: source, analyze: false, vision: false, keep: false,
                                     reader: fixture, refresh: {}), "saved additions can be reused")
        await mind.sourceWork?.value
        try expect(calls.visits == 2 && read(multi).match("松林") != nil && read(multi).match("Second chapter") != nil,
                   "full refresh does not revisit or drop manual text")
        try expect(mind.startSources([mixed], store: source, analyze: false, vision: false, keep: false,
                                     localOnly: true, reader: fixture, refresh: {}), "local-only selection")
        await mind.sourceWork?.value
        let partial = read(mixed)
        try expect(calls.visits == 2, "local selection never calls the site")
        try expect(partial.copy.pages[photo.id] != nil, "OCR text saved for the attached book page. " + (partial.copy.warning ?? ""))
        try expect(partial.unread && partial.needsLinkReading, "image OCR leaves the untouched link visible")
        try expect(try ThoughtState.read(source.root).sourceRun?.localOnly == true && partial.sourceLabel.contains("1 of 2"),
                   "selection survives reopen")
        try expect(partial.match("朝花夕拾") != nil && partial.match("Library day") != nil, "OCR and original searchable")
        try expect(mind.startSources([partial], store: source, analyze: false, vision: false, keep: false,
                                     linksOnly: true, reader: fixture, refresh: {}), "links-only selection")
        await mind.sourceWork?.value
        let complete = read(mixed)
        try expect(calls.visits == 3 && !complete.unread && complete.match("Sunday") != nil &&
                   complete.copy.pages[photo.id] == partial.copy.pages[photo.id], "link fills the gap without replacing OCR")
        try expect(try Data(contentsOf: complete.localFiles[0].url) == Data(contentsOf: image), "original photo unchanged")

        let legacyFolder = source.root.appendingPathComponent(".sources-v1")
        try FileManager.default.createDirectory(at: legacyFolder, withIntermediateDirectories: true)
        func v1(_ row: LibraryRow) -> URL { legacyFolder.appendingPathComponent(row.id + ".json") }
        let legacy = Data(#"{"pages":{},"order":[],"errors":{},"supplement":"Blue lighthouse · 蓝色灯塔"}"#.utf8)
        try legacy.write(to: v1(old))
        try legacy.write(to: v1(ambiguous))
        let migrated = read(old)
        try expect(!migrated.unread && migrated.refreshableLinks.isEmpty && migrated.match("蓝色灯塔") != nil,
                   "single v1 supplement remains protected")
        try expect(try Data(contentsOf: source.file(old.record, ".reading-v2.json")) == legacy &&
                   Data(contentsOf: v1(old)) == legacy, "v1 is retained and promoted byte for byte")
        try expect(read(ambiguous).unread && read(ambiguous).refreshableLinks.count == 2,
                   "v1 note-wide text cannot mark two links read")
        try mind.addSourceText("New excerpt", to: read(ambiguous), store: source, sourceID: ambiguous.linkFiles[0].id)
        try expect(read(ambiguous).match("蓝色灯塔") != nil && read(ambiguous).match("New excerpt") != nil &&
                   read(ambiguous).refreshableLinks.map(\.id) == [ambiguous.linkFiles[1].id], "both generations coexist")
        let dest = try library("destination")
        let transfer = [old, multi, mixed, ambiguous]
        try expect(try dest.merge(transfer.map(\.id), from: source).count == 4, "transfer full and partial readings")
        try expect(try dest.merge(transfer.map(\.id), from: source).isEmpty, "repeating a transfer is a no-op")
        let reopened = try LocalStore(root: dest.root)
        for row in transfer {
            try expect(try read(row, in: reopened).copy == read(row).copy && manifest(row, reopened) == manifest(row, source),
                       "reopened text, part state and manifest match")
        }
        try expect(read(old, in: reopened).match("蓝色灯塔") != nil && read(old).match("Blue lighthouse") != nil,
                   "search works on both sides")
        let previous = try library("incomplete")
        let dir = previous.root.appendingPathComponent(old.id)
        try FileManager.default.copyItem(at: source.root.appendingPathComponent(old.id), to: dir)
        try FileManager.default.removeItem(at: dir.appendingPathComponent(".reading-v2.json"))
        var failed = SourceCopy()
        let oldID = old.linkFiles[0].id
        failed.order = [oldID]
        failed.errors = [oldID: "Old network error"]
        failed.manual = [oldID]
        failed.problems = [oldID: .verification]
        try failed.save(old.record, in: previous)
        try expect(try previous.merge([old.id], from: source).isEmpty && read(old, in: previous).match("蓝色灯塔") != nil,
                   "repair an original copied by a pre-4.2.2 merge without duplicating it")
        let repaired = read(old, in: previous)
        try expect(repaired.copy.warning == nil && !repaired.needsLinkReading && repaired.refreshableLinks.isEmpty,
                   "restored single-source text resolves a stale target failure")
        try mind.addSourceText("Reviewed revision", to: repaired, store: previous)
        try expect(read(old, in: previous).match("Reviewed revision") != nil, "repaired data can be edited after reopening")
        try mind.addSourceText("Local revision", to: read(old), store: source)
        try rejects("conflicting additions cannot overwrite either library") { _ = try dest.merge([old.id], from: source) }
        try expect(try read(old).match("Local revision") != nil && read(old, in: dest).match("蓝色灯塔") != nil &&
                   (try Data(contentsOf: v1(old))) == legacy, "old file and both versions survive conflict")
        let damaged = Data("{bad".utf8)
        try damaged.write(to: v1(broken))
        try expect(read(broken).copy.loadIssue != nil, "bad legacy file is visible")
        try rejects("malformed input blocks a destructive save") { try mind.addSourceText("New", to: read(broken), store: source) }
        try rejects("malformed source aborts the staged import") { _ = try dest.merge([broken.id], from: source) }
        try expect(try Data(contentsOf: v1(broken)) == damaged && !FileManager.default.fileExists(atPath: dest.file(broken.record, "record.json").path),
                   "no partial original is committed")
        let corruptTarget = dest.file(old.record, ".reading-v2.json")
        try damaged.write(to: corruptTarget)
        try rejects("corrupt destination cannot be silently replaced") { _ = try dest.merge([old.id], from: source) }
        try expect(try Data(contentsOf: corruptTarget) == damaged, "corrupt destination retained for recovery")
        try expect(try rows.map { try manifest($0, source) } == before, "all original manifests unchanged")
        print("MIGRATION_OK", total)
    }
}
