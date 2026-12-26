import Foundation

@main enum PhoneDraftTests {
    static func main() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["JX_ACCEPT_CONTAINER"]!)
        let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
        let original = try Data(contentsOf: fixture)
        let first = try LocalStore(root: root.appendingPathComponent("A"))
        let other = try LocalStore(root: root.appendingPathComponent("B"))
        var count = 0
        func check(_ ok: Bool, _ message: String) throws {
            guard ok else { throw LocalFailure(message) }
            count += 1
            print("PASS", message)
        }
        func fails(_ perform: () throws -> Void) -> Bool {
            do { try perform(); return false } catch { return true }
        }
        let fm = FileManager.default
        var draft = PhoneDraft()
        try check(!draft.canCommit && !draft.hasContent, "empty capture disabled")
        draft.text = "  重读《朝花夕拾》，记下这句。\n  想起百草园。  "
        draft.link = "https://example.invalid/reading"
        try draft.persist(in: first)
        let part = ItemPart(id: ShareImport.newPartID(), kind: "image", position: 0,
                            filename: fixture.lastPathComponent, mime: "image/png")
        draft.parts = [part]
        let copy = PhoneDraft.directory(first).appendingPathComponent(part.id)
        try original.write(to: copy)
        try draft.persist(in: first)
        let reopened = try LocalStore(root: first.root)
        try check(try PhoneDraft.read(from: reopened) == draft, "exact draft, attachment name and stable IDs after reopening")
        try check(try reopened.records().isEmpty, "unpublished draft excluded from inbox and sync queue")
        try check(try PhoneDraft.read(from: other) == nil, "different library cannot see draft")
        var failed = draft
        failed.unfinishedImport = true
        try failed.persist(in: reopened)
        try check(try PhoneDraft.read(from: reopened)?.canCommit == false, "failed import survives restart and blocks partial save")
        try check(fails { _ = try failed.commit(to: reopened) }, "no partial save")
        failed.unfinishedImport = false
        failed.link = "invalid"
        try check(fails { _ = try failed.commit(to: reopened) }, "invalid link blocked")
        try draft.persist(in: reopened)
        try fm.removeItem(at: copy)
        try check(fails { _ = try draft.commit(to: reopened) }, "missing attachment blocks save")
        try check(try PhoneDraft.read(from: reopened) == draft && reopened.records().isEmpty, "draft retained and no partial record")
        try original.write(to: copy)
        let saved = try draft.commit(to: reopened)
        let retry = try draft.commit(to: reopened)
        try check(try saved.id == retry.id && reopened.records().count == 1, "retry kept one record")
        let parts = try reopened.itemManifest(saved)
        try check(parts.map(\.kind) == ["text", "link", "image"] && parts[0].text == draft.text
                  && parts[1].url == draft.link, "newlines, spaces, link and order retained")
        // Simulate interruption immediately after committing the record, before clearing the draft.
        let restarted = try LocalStore(root: first.root)
        try check(try PhoneDraft.read(from: restarted) == nil && !fm.fileExists(atPath: copy.path), "verified interrupted save clears only draft")
        try check(try Data(contentsOf: restarted.file(saved, "parts/" + part.id)) == original, "all \(original.count) original bytes retained")
        draft.text = "不同内容"
        try draft.persist(in: restarted)
        try original.write(to: copy)
        try check(fails { _ = try PhoneDraft.read(from: restarted) } && fm.fileExists(atPath: copy.path), "conflicting content preserved")
        try PhoneDraft.clear(in: restarted)
        try check(try restarted.records().count == 1 && !fm.fileExists(atPath: copy.path), "discard does not remove published record")
        var textOnly = PhoneDraft()
        textOnly.text = "临时"
        try textOnly.persist(in: restarted)
        textOnly.text = ""
        try textOnly.persist(in: restarted)
        try check(try PhoneDraft.read(from: restarted) == nil, "clearing the last character removes empty draft")
        var legacy = PhoneDraft()
        legacy.edit("Keep my earlier draft")
        try legacy.persist(in: other)
        let old = try ShareImport.save(legacy.payload(in: other), note: "", recordID: legacy.id, source: "iPhone 速记", store: other)
        let until = Date().addingTimeInterval(60)
        try JSONEncoder().encode(until).write(to: other.file(old, ".undo-until"))
        try check(try PhoneDraft.read(from: other) == nil && other.records().count == 1, "reconcile a 4.2.1 save under the legacy source label")
        try check(other.undoDeadline(old) == until && !other.readyToSync(old), "legacy undo hold still prevents sync")
        print("PHONE_DRAFT_OK", count)
    }
}
