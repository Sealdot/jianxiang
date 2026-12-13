import Foundation
import Darwin

// A shared record may first be archived offline or through another device. The durable route
// keeps the two formats from silently creating two copies in the same physical Vault.
enum KnowledgeVaultRoute {
    enum Mode: String { case local, paired }
    static func existing(root: URL, record: String) throws -> Mode? {
        let path = root.appendingPathComponent(record + ".mode")
        let data: Data
        do { data = try Data(contentsOf: path) }
        catch let e as CocoaError where e.code == .fileReadNoSuchFile { return nil }
        guard let mode = Mode(rawValue: String(decoding: data, as: UTF8.self)) else { throw LocalFailure("Could not read the archive source.") }
        return mode
    }

    static func reserve(_ mode: Mode, root: URL, record: String) throws {
        guard UUID(uuidString: record) != nil else { throw LocalFailure("Invalid archive record ID.") }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let pending = root.appendingPathComponent("." + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: pending) }
        let dest = root.appendingPathComponent(record + ".mode")
        try Data(mode.rawValue.utf8).write(to: pending, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: pending)
        try file.synchronize()
        try file.close()
        if link(pending.path, dest.path) != 0, errno != EEXIST { throw LocalFailure("Could not register the archive source.") }
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw LocalFailure("Could not save the archive source.") }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw LocalFailure("Could not save the archive source.") }
        guard try existing(root: root, record: record) == mode else {
            throw LocalFailure(mode == .paired ? "This record is already in a local vault. Open its details on Mac to verify the archive or save a new version."
                                               : "This record was archived through a paired library. Reconnect to that library to verify the same destination.")
        }
    }
}
