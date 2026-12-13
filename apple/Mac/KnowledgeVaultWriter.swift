import Foundation
import CryptoKit
import Darwin

struct VaultOriginal: Sendable {
    let path: String
    let digest: String
    let size: Int?
    let source: URL
}

struct VaultReceipt: Codable, Sendable {
    struct Note: Codable, Sendable { let path: String; let sha256: String }
    struct File: Codable, Sendable { let path: String; let digest: String; let sha256: String }
    let note: Note
    let files: [File]
}

/// Each operation publishes one directory. The private journal distinguishes an interrupted rename
/// from a user moving or deleting an already published note. No existing Vault file is replaced.
enum KnowledgeVaultWriter {
    static let folder = "Jianxiang Archive"
    private static let fm = FileManager.default
    private enum Phase: String, Codable { case preparing, publishing, verified }
    private struct Journal: Codable { let stage: String; let phase: Phase }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "cn.jianxiang.vault", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func checked(_ descriptor: Int32) throws -> Int32 {
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return descriptor
    }

    private static func sync(_ descriptor: Int32) throws {
        guard fsync(descriptor) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private static func leaf(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 && !value.hasPrefix(".")
            && !value.contains("/") && !value.contains("\\") && !value.contains(":")
            && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    static func safeLeaf(_ value: String) -> String {
        let bad = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\\/:*?\"<>|"))
        let clean = value.components(separatedBy: bad).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        var result = ""
        for c in clean {
            guard result.utf8.count + String(c).utf8.count <= 150 else { break }
            result.append(c)
        }
        return result.isEmpty ? "Original" : result
    }

    static func markdownLink(label: String, path: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~/")
        let encoded = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let title = label.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
            .components(separatedBy: .newlines).joined(separator: " ")
        return "[\(title)](\(encoded))"
    }

    private static func directory(_ parent: Int32, _ name: String, create: Bool) throws -> Int32 {
        if create && mkdirat(parent, name, 0o700) != 0 && errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return try checked(openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
    }

    private static func exists(_ parent: Int32, _ name: String) throws -> Bool {
        var st = stat()
        if fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        if errno == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func input(_ descriptor: Int32) throws -> FileHandle {
        let fd = try checked(descriptor)
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw failure("The file moved or its type changed.")
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func newFile(_ parent: Int32, _ leaf: String) throws -> FileHandle {
        let descriptor = try checked(openat(parent, leaf, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600))
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    @discardableResult
    private static func stream(_ handle: FileHandle, to destination: FileHandle? = nil) throws -> (sha: String, size: Int) {
        defer { try? handle.close() }
        var sha = SHA256(), size = 0
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            sha.update(data: chunk)
            size += chunk.count
            try destination?.write(contentsOf: chunk)
        }
        return (sha.finalize().map { String(format: "%02x", $0) }.joined(), size)
    }

    private static func check(_ result: (sha: String, size: Int), _ file: VaultOriginal) throws {
        guard result.sha == file.digest, file.size == nil || file.size == result.size else {
            throw failure("“\(file.path)” changed. Existing files are intact.")
        }
    }

    static func hashFile(_ url: URL) throws -> String {
        try stream(input(open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))).sha
    }

    private static func verify(parent: Int32, directory name: String, operation: String, noteName: String,
                               note: Data, originals: [VaultOriginal]) throws -> VaultReceipt {
        let bundle = try directory(parent, name, create: false)
        defer { close(bundle) }
        let result = try stream(input(openat(bundle, noteName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)))
        guard result.sha == hash(note), result.size == note.count else {
            throw failure("Someone edited the note in your vault. Your edits are intact.")
        }
        let prefix = "\(folder)/\(operation)/"
        var files: [VaultReceipt.File] = []
        if !originals.isEmpty {
            let attachments = try directory(bundle, "attachments", create: false)
            defer { close(attachments) }
            for file in originals {
                let leaf = String(file.path.dropFirst("attachments/".count))
                let handle = try input(openat(attachments, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
                let result = try stream(handle)
                try check(result, file)
                files.append(.init(path: prefix + file.path, digest: file.digest, sha256: result.sha))
            }
        }
        return .init(note: .init(path: prefix + noteName, sha256: result.sha), files: files)
    }

    // Called only for a fresh stage created by this process. Children are addressed relative
    // to no-follow directory descriptors, so a concurrent rename cannot redirect cleanup.
    private static func discardStage(parent: Int32, stage: String, noteName: String, originals: [VaultOriginal]) {
        guard let bundle = try? directory(parent, stage, create: false) else { return }
        defer { close(bundle) }
        if let attachments = try? directory(bundle, "attachments", create: false) {
            for original in originals { unlinkat(attachments, String(original.path.dropFirst("attachments/".count)), 0) }
            close(attachments)
            unlinkat(bundle, "attachments", AT_REMOVEDIR)
        }
        unlinkat(bundle, noteName, 0)
        unlinkat(parent, stage, AT_REMOVEDIR)
    }

    static func publish(root: URL, journalDirectory: URL, operation: String, noteName: String, markdown: String,
                        originals: [VaultOriginal], beforePublish: () throws -> Void = {}) throws -> VaultReceipt {
        guard UUID(uuidString: operation)?.uuidString.lowercased() == operation,
              leaf(noteName), noteName.lowercased().hasSuffix(".md") else {
            throw failure("Invalid archive operation or note filename.")
        }
        var paths = Set<String>()
        for item in originals {
            guard item.path.hasPrefix("attachments/"), leaf(String(item.path.dropFirst("attachments/".count))),
                  item.digest.utf8.count == 64, item.digest.allSatisfy({ "0123456789abcdef".contains($0) }),
                  paths.insert(item.path.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
                throw failure("The archive contains duplicate or unsafe attachment names.")
            }
        }

        let rootFD = try checked(open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        defer { close(rootFD) }
        let parent = try directory(rootFD, folder, create: true)
        defer { close(parent) }
        try sync(rootFD)
        try fm.createDirectory(at: journalDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = try checked(open(journalDirectory.appendingPathComponent(operation + ".lock").path,
                                    O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600))
        defer { close(lock) }
        while flock(lock, LOCK_EX) != 0 {
            if errno != EINTR { throw failure("Could not coordinate simultaneous requests for this record.") }
        }
        let note = Data(markdown.utf8)
        let journalURL = journalDirectory.appendingPathComponent(operation + ".json")
        let journal: Journal?
        do { journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalURL)) }
        catch let e as CocoaError where e.code == .fileReadNoSuchFile { journal = nil }
        func record(_ stage: String, phase: Phase) throws {
            try JSONEncoder().encode(Journal(stage: stage, phase: phase)).write(to: journalURL, options: .atomic)
            let handle = try FileHandle(forWritingTo: journalURL)
            defer { try? handle.close() }
            try handle.synchronize()
            let directory = try checked(open(journalDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
            defer { close(directory) }
            try sync(directory)
        }
        func read(_ name: String) throws -> VaultReceipt {
            try verify(parent: parent, directory: name, operation: operation, noteName: noteName, note: note, originals: originals)
        }
        if try exists(parent, operation) {
            guard journal != nil else { throw failure("A file already exists at that path. Your files are intact.") }
            let proof = try read(operation)
            try beforePublish()
            if journal?.phase != .verified { try record("", phase: .verified) }
            return proof
        }
        if let journal, journal.phase == .preparing {
            // A prior process exited while copying these exact selected materials. Only known
            // leaves in its own private staging directory may be removed.
            guard journal.stage.hasPrefix(".jx-stage-"),
                  UUID(uuidString: String(journal.stage.dropFirst(".jx-stage-".count))) != nil else {
                throw failure("Invalid archive staging data. Check the connected vault.")
            }
            discardStage(parent: parent, stage: journal.stage, noteName: noteName, originals: originals)
            if try exists(parent, journal.stage) { throw failure("The staged content changed. Check your vault.") }
        }
        let stage: String
        if let journal, journal.phase != .preparing {
            guard journal.phase == .publishing, journal.stage.hasPrefix(".jx-stage-"),
                  UUID(uuidString: String(journal.stage.dropFirst(".jx-stage-".count))) != nil,
                  try exists(parent, journal.stage) else {
                throw failure("The archive moved or was deleted. Check the location of the note in your vault.")
            }
            stage = journal.stage
            _ = try read(stage)
        } else {
            stage = ".jx-stage-" + UUID().uuidString.lowercased()
            try record(stage, phase: .preparing)
            guard mkdirat(parent, stage, 0o700) == 0 else { throw failure("Could not stage this archive.") }
            var keep = false
            defer { if !keep { discardStage(parent: parent, stage: stage, noteName: noteName, originals: originals) } }
            let bundle = try directory(parent, stage, create: false)
            defer { close(bundle) }
            if !originals.isEmpty {
                let attachments = try directory(bundle, "attachments", create: true)
                defer { close(attachments) }
                for file in originals {
                    let dst = try newFile(attachments, String(file.path.dropFirst("attachments/".count)))
                    defer { try? dst.close() }
                    let source = try input(open(file.source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
                    try check(stream(source, to: dst), file)
                    try dst.synchronize()
                    try dst.close()
                }
                try sync(attachments)
            }
            let file = try newFile(bundle, noteName)
            defer { try? file.close() }
            try file.write(contentsOf: note)
            try file.synchronize()
            try file.close()
            try sync(bundle)
            try sync(parent)
            _ = try read(stage)
            try beforePublish()
            try record(stage, phase: .publishing)
            keep = true
        }
        try beforePublish()
        guard renameatx_np(parent, stage, parent, operation, UInt32(RENAME_EXCL)) == 0 else {
            throw failure("The archive conflicts with existing content. Check your vault.")
        }
        try sync(parent)
        let proof = try read(operation)
        try record("", phase: .verified)
        return proof
    }
}
