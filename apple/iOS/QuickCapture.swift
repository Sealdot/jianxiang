import Foundation
import Darwin
import CryptoKit

/// A shortcut never opens, persists, or clears the editable draft.
enum QuickCapture {
    static let shortcutSource = "iPhone Shortcuts"
    static let homeSource = LocalRecord.quickSource
    static let changed = Notification.Name("JianxiangExternalCapture")

    struct Receipt: Sendable {
        let record: LocalRecord
        let duplicate: Bool
    }

    private struct Recent: Codable {
        let id: String
        let digest: Data
        let date: Date
    }

    static func shortcut(_ text: String, store: LocalStore, allowDuplicate: Bool = false) throws -> Receipt {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LocalFailure("Copy some text or a link first.")
        }
        var incoming = PhoneDraft()
        incoming.edit(text)
        return try save(incoming, in: store, fromShortcut: true, allowDuplicate: allowDuplicate)
    }

    private static func locked<T>(_ store: LocalStore, _ work: () throws -> T) throws -> T {
        let fd = Darwin.open(store.root.appendingPathComponent(".phone-capture.lock").path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { throw LocalFailure("Cannot open the library. Try again later.") }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw LocalFailure("Try saving again shortly.") }
        return try work()
    }

    static func save(_ draft: PhoneDraft, in store: LocalStore, fromShortcut: Bool = false,
                     allowDuplicate: Bool = false) throws -> Receipt {
        let payload = try draft.payload(in: store)
        let content = try payload.map { input -> [String?] in
            let p = input.part
            return [p.kind, p.text, p.url, p.filename, p.mime, try input.file.map(store.checksum)]
        }
        let digest = Data(SHA256.hash(data: try JSONEncoder().encode(content)))
        return try locked(store) {
            let index = store.root.appendingPathComponent(".phone-recent.json")
            var recent = (try? JSONDecoder().decode([Recent].self, from: Data(contentsOf: index))) ?? []
            let now = Date()
            recent = recent.filter { (0..<30).contains(now.timeIntervalSince($0.date)) }
            if !allowDuplicate, let hit = recent.last(where: { $0.digest == digest }),
               hit.id != draft.id, UUID(uuidString: hit.id) != nil,
               let data = try? Data(contentsOf: store.root.appendingPathComponent(hit.id).appendingPathComponent("record.json")),
               let record = try? JSONDecoder().decode(LocalRecord.self, from: data), record.id == hit.id,
               let commit = try? store.itemCommit(record), (try? store.verifyItem(record, commit: commit)) != nil {
                return Receipt(record: record, duplicate: true)
            }
            let saved = try store.item(payload, source: fromShortcut ? shortcutSource : homeSource,
                                       id: draft.id, allowUndo: !fromShortcut)
            recent.append(Recent(id: saved.id, digest: digest, date: Date()))
            // This short-lived index is only a convenience; record.json and commit.json
            // remain authoritative even if the index cannot be written.
            try? JSONEncoder().encode(recent.suffix(64)).write(to: index, options: .atomic)
            return Receipt(record: saved, duplicate: false)
        }
    }

    static func returned(_ store: LocalStore) -> URL {
        store.root.appendingPathComponent(".iphone-returned-draft", isDirectory: true)
    }

    // Swap directories including opaque original files. Never replace a newer draft.
    static func switchDraft(in store: LocalStore) throws -> PhoneDraft {
        let active = PhoneDraft.directory(store), other = returned(store)
        let both = FileManager.default.fileExists(atPath: active.path)
        if both {
            guard renameatx_np(AT_FDCWD, active.path, AT_FDCWD, other.path, UInt32(RENAME_SWAP)) == 0
            else { throw LocalFailure("Could not switch drafts. Both copies were kept.") }
        } else { try FileManager.default.moveItem(at: other, to: active) }
        do {
            guard let draft = try PhoneDraft.read(from: store) else { throw LocalFailure("Cannot read the recovered draft.") }
            return draft
        } catch {
            // Keep subsequent edits on the original draft if the other cannot load.
            if both {
                if renameatx_np(AT_FDCWD, active.path, AT_FDCWD, other.path, UInt32(RENAME_SWAP)) != 0,
                   !FileManager.default.fileExists(atPath: active.path) {
                    try FileManager.default.moveItem(at: other, to: active)
                }
            } else if FileManager.default.fileExists(atPath: active.path) {
                try FileManager.default.moveItem(at: active, to: other)
            }
            throw LocalFailure("Cannot read the other draft. The current draft was kept.")
        }
    }

    /// The sync engine holds .sync.lock while enumerating and sending. Race an
    /// expiring hold under that same lock and only undo an unmodified local item.
    static func undo(_ record: LocalRecord, draft: PhoneDraft, in store: LocalStore) throws {
        try locked(store) {
            let fm = FileManager.default
            let fd = Darwin.open(store.root.appendingPathComponent(".sync.lock").path, O_RDWR | O_CREAT, 0o600)
            guard fd >= 0 else { throw LocalFailure("Cannot check sync status.") }
            defer { Darwin.close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw LocalFailure("Sync in progress. Try again shortly.") }
            guard record.id == draft.id, UUID(uuidString: record.id) != nil,
                  let deadline = store.undoDeadline(record), deadline > Date(),
                  !store.acknowledged(record,"commit") else { throw LocalFailure("The undo period ended. The note was kept.") }
            let original = store.root.appendingPathComponent(record.id)
            let names = try fm.contentsOfDirectory(atPath: original.path)
            guard names.allSatisfy({ ["parts","record.json","commit.json",".undo-until"].contains($0)
                || $0.hasPrefix("ocr-") || $0.hasPrefix("candidate-") }) else {
                throw LocalFailure("The note changed. The original was kept.")
            }
            let target = returned(store)
            guard !fm.fileExists(atPath: target.path) else { throw LocalFailure("Review the previous recovered draft first.") }
            try store.verifyItem(record, commit: store.itemCommit(record))
            let stage = store.root.appendingPathComponent(".staging-undo-" + UUID().uuidString)
            try fm.createDirectory(at: stage, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: stage) }
            for part in draft.parts {
                try fm.copyItem(at: store.file(record,"parts/" + part.id), to: stage.appendingPathComponent(part.id))
            }
            try JSONEncoder().encode(draft).write(to: stage.appendingPathComponent("draft.json"), options: .atomic)
            try fm.moveItem(at: stage, to: target)
            do {
                let removed = store.root.appendingPathComponent(".staging-undone-" + UUID().uuidString)
                try fm.moveItem(at: original, to: removed)
                try? fm.removeItem(at: removed)
            } catch {
                try? fm.removeItem(at: target)
                throw error
            }
        }
    }
}
