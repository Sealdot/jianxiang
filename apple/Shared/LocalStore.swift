import Foundation
import CryptoKit
import Darwin
import Security
import LocalAuthentication

#if os(macOS)
enum MacRuntimeProfile {
    static let isPreview = ProcessInfo.processInfo.arguments.contains("--jx-isolated-preview")
    static let dataDirectory = isPreview ? "Jianxiang-3-Preview" : "Jianxiang"
    static let preferenceDomain = "cn.jianxiang.personal.mac.preview3"
    static let preferences: UserDefaults = {
        guard isPreview else { return .standard }
        guard let defaults = UserDefaults(suiteName: preferenceDomain) else {
            preconditionFailure("Could not open preview preferences.")
        }
        defaults.register(defaults: ["hotkeyDisabled": true])
        return defaults
    }()
}
#endif

// A redirect must not forward a pairing code, device credential or private original.
final class PairedEndpoint: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = PairedEndpoint()
    #if os(macOS)
    private static let measuring = ProcessInfo.processInfo.environment["JX_MEASURE_NETWORK"] == "1"
    static func observe(_ event: @autoclosure () -> String) {
        guard measuring else { return }
        try? FileHandle.standardError.write(contentsOf: Data(("JX_NETWORK " + event() + "\n").utf8))
    }
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        Self.observe("created task=\(task.taskIdentifier)")
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard Self.measuring else { return }
        let fetched = metrics.transactionMetrics.filter { $0.resourceFetchType == .networkLoad }.count
        Self.observe("measured task=\(task.taskIdentifier) transactions=\(metrics.transactionMetrics.count) network=\(fetched)")
    }
    #endif
    static let session: URLSession = {
        // The Web pairing endpoint also sets a device cookie. Native clients use only the Keychain.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: shared, delegateQueue: nil)
    }()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct LocalFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum SourceProblem: String, Codable { case verification, unavailable, noText }

// The original and its sync manifest are immutable. Store a separate, device-only
// reading for each part, so one unavailable source never erases a good extraction.
struct SourcePage: Codable, Equatable {
    var title: String
    var body: String
    var kind: String
    var clipped = false
    static let limit = 48000
    init(_ title: String, _ body: String, _ kind: String, clipped: Bool = false) {
        self.title = String(title.trimmingCharacters(in:.whitespacesAndNewlines).prefix(200))
        self.body = String(body.trimmingCharacters(in:.whitespacesAndNewlines).prefix(Self.limit))
        self.kind = kind
        self.clipped = clipped || body.count > Self.limit
    }
}
struct SourceCopy: Codable, Equatable {
    var pages = [String: SourcePage]()
    var errors = [String: String]()
    var supplement = ""
    var manual:Set<String>?
    var confirmed:Set<String>?
    var problems:[String:SourceProblem]?
    var completedParts:Set<String>?
    var connectionFailure:Bool?
    var order = [String]()
    // Legacy additions without a part ID stay note-wide on multi-source notes.
    var additions: [String: String]?
    var loadIssue: String?
    private static let archiveName = ".reading-v2.json"
    private static let fileLock = NSRecursiveLock()
    private static let damaged = "Saved source text could not be read. The file was kept. Check device access or restore a backup before editing."
    private static let conflict = "The two libraries have different saved text for this source. Both originals are unchanged. Review both copies before merging."

    private static func data(at url: URL) throws -> Data? {
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw LocalFailure(damaged) }
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    private static func write(_ bytes: Data, in directory: URL) throws {
        let file = directory.appendingPathComponent(archiveName)
        #if os(iOS)
        try bytes.write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try bytes.write(to: file, options: .atomic)
        #endif
    }

    // A missing file means no reading. A locked, malformed or truncated file
    // must never look like an empty reading that a refresh may overwrite.
    private static func load(_ id: String, in store: LocalStore, migrate: Bool = false) throws -> Self? {
        guard UUID(uuidString: id) != nil else { throw LocalFailure(damaged) }
        let dir = store.root.appendingPathComponent(id, isDirectory: true)
        let saved = try data(at: dir.appendingPathComponent(archiveName))
        let legacy = store.root.appendingPathComponent(".sources-v1").appendingPathComponent(id + ".json")
        guard let bytes = try saved ?? data(at: legacy) else { return nil }
        let value = try JSONDecoder().decode(Self.self, from: bytes)
        guard value.loadIssue == nil else { throw LocalFailure(damaged) }
        if saved == nil && migrate {
            // Preserve every byte of v1, including unknown fields. Leave its
            // file intact for recovery. If space is low, reading v1 still works.
            try? write(bytes, in: dir)
        }
        return value
    }

    static func read(_ id: String, in store: LocalStore) -> Self {
        fileLock.lock()
        defer { fileLock.unlock() }
        do { return try load(id, in: store, migrate: true) ?? Self() }
        catch {
            var blocked = Self()
            blocked.loadIssue = damaged
            return blocked
        }
    }

    func save(_ record: LocalRecord, in store: LocalStore, replacing expected: Self? = nil) throws {
        Self.fileLock.lock()
        defer { Self.fileLock.unlock() }
        guard loadIssue == nil, try JSONDecoder().decode(LocalRecord.self, from: Data(contentsOf: store.file(record, "record.json"))) == record else {
            throw LocalFailure("The original changed or is unavailable. Reopen Library.")
        }
        let prior = try Self.load(record.id, in: store) ?? Self()
        guard prior == (expected ?? Self()) else {
            throw LocalFailure("Saved source text changed. Reopen the note before editing.")
        }
        try Self.write(JSONEncoder().encode(self), in: store.root.appendingPathComponent(record.id))
    }

    // Stage the reading with a new record, or repair an identical record copied
    // by older builds. Never copy the sync queue, credentials or AI state.
    static func merge(_ id: String, from source: LocalStore, to target: LocalStore, stage: URL?) throws {
        fileLock.lock()
        defer { fileLock.unlock() }
        guard let incoming = try load(id, in: source) else { return }
        let existing = try load(id, in: target)
        var result = existing ?? incoming
        if let local = existing, local != incoming {
            guard local.supplement.isEmpty || incoming.supplement.isEmpty || local.supplement == incoming.supplement else {
                throw LocalFailure(conflict)
            }
            if result.supplement.isEmpty { result.supplement = incoming.supplement }
            for (key, value) in incoming.additions ?? [:] {
                guard local.additions?[key] == nil || local.additions?[key] == value else { throw LocalFailure(conflict) }
                if result.additions == nil { result.additions = [:] }
                result.additions?[key] = value
            }
            for (key, page) in incoming.pages {
                guard local.pages[key] == nil || local.pages[key] == page else { throw LocalFailure(conflict) }
                result.pages[key] = page
            }
            for key in incoming.order where !result.order.contains(key) { result.order.append(key) }
            result.confirmed = (local.confirmed ?? []).union(incoming.confirmed ?? [])
            result.completedParts = (local.completedParts ?? []).union(incoming.completedParts ?? [])
            for (key, error) in incoming.errors where local.errors[key] == nil && local.pages[key] == nil {
                result.errors[key] = error
                if let issue = incoming.problems?[key] {
                    if result.problems == nil { result.problems = [:] }
                    result.problems?[key] = issue
                }
                if incoming.manual?.contains(key) == true { result.manual = (result.manual ?? []).union([key]) }
            }
            for key in result.order where result.additions?[key] != nil || result.confirmed?.contains(key) == true ||
                (local.pages[key] == nil && incoming.pages[key] != nil && incoming.errors[key] == nil) {
                result.errors[key] = nil
                result.problems?[key] = nil
                result.manual?.remove(key)
            }
        }
        if stage == nil && existing == result { return }
        let directory = stage ?? target.root.appendingPathComponent(id)
        try write(JSONEncoder().encode(result), in: directory)
    }
}

struct LocalRecord: Codable, Identifiable, Sendable, Equatable {
    static let quickSource = "iPhone Quick Capture"
    var isQuickCapture: Bool { source == Self.quickSource || source == "iPhone 速记" }

    let id: String
    let kind: String
    let capturedAt: String
    let source: String
    var text: String?
    var url: String?
    var mime: String?
    var filename: String?
}

struct Recognition: Codable, Sendable {
    let status: String
    let text: String
    let candidate: String?
    static let failed = Recognition(status: "failed", text: "", candidate: nil)
}

struct ClueOperation: Codable {
    let operationId: String
    let baseVersion: Int
    let changes: [String:String]
}

// One submitted piece of a composite item: text, link, or a named original file.
struct ItemPart: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let kind: String
    var position: Int
    var text: String?
    var url: String?
    var digest: String?
    var filename: String?
    var mime: String?
}

struct ItemPartDraft {
    var part: ItemPart
    var file: URL?
}

// The persisted commit request. Keeping the operation id on disk lets a crash or
// offline retry repeat the identical request instead of starting a second one.
struct ItemCommit: Codable {
    let operationId: String
    let baseVersion: Int
    let source: String
    let captured_at: String
    let manifest: [ItemPart]
}

struct LibraryIdentity: Codable, Equatable, Sendable {
    let libraryId: String
    let serverInstanceId: String
    var profile: String?
}

// The non-secret pointer is the commit record. Each account is immutable so restoring an
// older configuration cannot send a later library's token to the restored address.
enum PairingKeychain: String, Codable { case device, macLocal }

protocol PairingSecrets {
    func add(_ value: Data, account: UUID) throws -> PairingKeychain
    func read(_ account: UUID, in storage: PairingKeychain) throws -> Data
    func remove(_ account: UUID, from storage: PairingKeychain) throws -> Bool
}

struct PairingKeychainFailure: LocalizedError {
    let status: OSStatus
    var errorDescription: String? { "Keychain unavailable (\(status)). Unlock your device and verify the app signature." }
}

struct SystemPairingSecrets: PairingSecrets {
    let accessGroup: String?
    #if os(macOS)
    let service = MacRuntimeProfile.isPreview ? "cn.jianxiang.personal.preview3.pairing.v1" : "cn.jianxiang.personal.pairing.v1"
    #else
    let service = "cn.jianxiang.personal.pairing.v1"
    #endif
    var insert: (CFDictionary) -> OSStatus = { SecItemAdd($0, nil) }
    var lookup: (CFDictionary, inout CFTypeRef?) -> OSStatus = { SecItemCopyMatching($0, &$1) }
    var discard: (CFDictionary) -> OSStatus = { SecItemDelete($0) }

    private func query(_ account: UUID, storage: PairingKeychain) throws -> [CFString: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        var attributes: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service,
            kSecAttrAccount: account.uuidString, kSecUseAuthenticationContext: context
        ]
        if storage == .device {
            attributes[kSecAttrSynchronizable] = false
            #if os(macOS)
            attributes[kSecUseDataProtectionKeychain] = true
            #elseif JX_PRIVATE_PHONE
            // The standalone iPhone build keeps the original default device keychain.
            #else
            // Both iOS targets are signed members of this App Group, itself an authorized
            // keychain access group. Never silently write into either target's private group.
            guard let accessGroup, !accessGroup.isEmpty else {
                throw LocalFailure("Configure a shared App Group for the app and its share extension.")
            }
            attributes[kSecAttrAccessGroup] = accessGroup
            #endif
        } else {
            #if os(macOS)
            // The file-based keychain does not participate in iCloud Keychain.
            attributes[kSecUseDataProtectionKeychain] = false
            #else
            throw LocalFailure("This device cannot read the Mac pairing configuration.")
            #endif
        }
        return attributes
    }

    func add(_ value: Data, account: UUID) throws -> PairingKeychain {
        func addItem(_ storage: PairingKeychain) throws -> OSStatus {
            var attributes = try query(account, storage: storage)
            attributes[kSecValueData] = value
            if storage == .device {
                attributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
            return insert(attributes as CFDictionary)
        }
        let status = try addItem(.device)
        if status == errSecSuccess { return .device }
        #if os(macOS)
        // Ad hoc Mac builds have no profile authorizing a data-protection access group.
        // Do not switch providers for locked keychains, denied access, or transient errors.
        if status == errSecMissingEntitlement {
            let localStatus = try addItem(.macLocal)
            guard localStatus == errSecSuccess else { throw PairingKeychainFailure(status: localStatus) }
            return .macLocal
        }
        #endif
        throw PairingKeychainFailure(status: status)
    }

    func read(_ account: UUID, in storage: PairingKeychain) throws -> Data {
        var attributes = try query(account, storage: storage)
        attributes[kSecReturnData] = true
        attributes[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = lookup(attributes as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            throw PairingKeychainFailure(status: status)
        }
        return data
    }

    func remove(_ account: UUID, from storage: PairingKeychain) throws -> Bool {
        let attributes = try query(account, storage: storage)
        let status = discard(attributes as CFDictionary)
        if status == errSecSuccess { return true }
        if status == errSecItemNotFound { return false }
        #if os(macOS)
        if storage == .device && status == errSecMissingEntitlement { return false }
        #endif
        throw PairingKeychainFailure(status: status)
    }
}

struct PairingConfiguration {
    let directory: URL
    let preferences: UserDefaults
    let secrets: any PairingSecrets
    let fallbackAddress: String
    var removeLegacyCookie: ((Connection) -> Void)? = nil

    private struct Reference: Codable {
        let account: UUID
        let storage: PairingKeychain
        let address: String
        let identity: LibraryIdentity?
        var offline: Connection { Connection(address: address, key: "", identity: identity) }
    }

    private var active: URL { directory.appendingPathComponent("connection.json") }
    private var staging: URL { directory.appendingPathComponent("pending-account") }
    private func reference() throws -> Reference? {
        do { return try JSONDecoder().decode(Reference.self, from: Data(contentsOf: active)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = Darwin.open(directory.appendingPathComponent(".pairing.lock").path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { throw LocalFailure("Cannot access local pairing settings.") }
        defer { Darwin.close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw LocalFailure("Pairing settings are busy. Try again.") }
        }
        preferences.synchronize() // Refresh the shared legacy domain before migrating or removing it.
        return try body()
    }

    // Recover an interrupted add without enumerating the keychain. Previously published
    // accounts can still be referenced by configuration backups and must be retained.
    private func recoverStaging() throws {
        let data: Data
        do { data = try Data(contentsOf: staging) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return }
        let account = try JSONDecoder().decode(UUID.self, from: data)
        let published: Reference?
        do { published = try reference() }
        catch is DecodingError {
            // A corrupt configuration cannot identify which account was committed. Preserve both
            // the keychain entries and the old file until an explicit pairing repairs the pointer.
            return
        }
        if published?.account != account, try !secrets.remove(account, from: .device) {
            #if os(macOS)
            _ = try secrets.remove(account, from: .macLocal)
            #endif
        }
        try FileManager.default.removeItem(at: staging)
    }

    private var legacy: Connection { Connection.legacy(preferences, fallback: fallbackAddress) }

    private func clearVerifiedLegacy(_ verified: Connection) {
        guard !verified.key.isEmpty, legacy.matches(verified) else { return }
        removeLegacyCookie?(verified)
        preferences.removeObject(forKey: "pairingKey")
        preferences.synchronize()
    }

    private func commit(_ connection: Connection) throws {
        let account = UUID()
        let bytes = try JSONEncoder().encode(connection)
        try JSONEncoder().encode(account).write(to: staging, options: .atomic)
        let storage: PairingKeychain
        do { storage = try secrets.add(bytes, account: account) }
        catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        do {
            guard try secrets.read(account, in: storage) == bytes else {
                throw LocalFailure("Keychain verification failed. The previous pairing is intact.")
            }
            let pointer = Reference(account: account, storage: storage, address: connection.address, identity: connection.identity)
            try JSONEncoder().encode(pointer).write(to: active, options: .atomic)
        } catch {
            // Leave the journal available when a locked keychain cannot discard the staged item.
            if (try? secrets.remove(account, from: storage)) != nil { try? FileManager.default.removeItem(at: staging) }
            throw error
        }
        clearVerifiedLegacy(connection)
        try? FileManager.default.removeItem(at: staging)
    }

    private func read(_ pointer: Reference) throws -> Connection {
        let data = try secrets.read(pointer.account, in: pointer.storage)
        let value = try JSONDecoder().decode(Connection.self, from: data)
        guard value.address == pointer.address, value.identity == pointer.identity, !value.key.isEmpty else {
            throw LocalFailure("Pairing settings and Keychain point to different libraries.")
        }
        clearVerifiedLegacy(value)
        return value
    }

    func disconnect() throws {
        try locked {
            // An interrupted removal must never cause old flat preferences to pair again.
            let prior = legacy
            if !prior.key.isEmpty { removeLegacyCookie?(prior) }
            preferences.removeObject(forKey: "pairingKey")
            preferences.removeObject(forKey: "libraryIdentity")
            preferences.synchronize()
            if FileManager.default.fileExists(atPath: active.path) {
                try FileManager.default.removeItem(at: active)
            }
            // Keep published accounts available to explicit configuration restores.
            try? recoverStaging()
        }
    }

    // Saving on behalf of Shortcuts must never fall back to an unrelated library
    // if a published pairing pointer is inaccessible. No secret is needed to save.
    func withCaptureIdentity<T>(_ body: (LibraryIdentity?) throws -> T) throws -> T {
        try locked {
            if let pointer = try reference() { return try body(pointer.identity) }
            if let legacy = preferences.object(forKey: "libraryIdentity") {
                guard let encoded = legacy as? Data else { throw LocalFailure("Cannot read the current library identity.") }
                return try body(JSONDecoder().decode(LibraryIdentity.self, from: encoded))
            }
            return try body(nil)
        }
    }

    func current() -> Connection {
        do {
            return try locked {
                // Cleanup of an unrelated staged account cannot block an established pairing.
                let canWrite = (try? recoverStaging()) != nil
                if let pointer = try reference() {
                    // Only a verified binding may supply a token for an active pointer.
                    return (try? read(pointer)) ?? pointer.offline
                }
                let previous = legacy
                if canWrite && !previous.key.isEmpty { try? commit(previous) }
                return previous
            }
        } catch {
            // A malformed/inaccessible published configuration must not borrow a legacy token.
            do {
                if let pointer = try reference() { return pointer.offline }
                return legacy
            } catch { return Connection(address: fallbackAddress, key: "") }
        }
    }

    func save(_ connection: Connection) throws {
        try connection.validate()
        guard !connection.key.isEmpty else { throw LocalFailure("No pairing credentials to save.") }
        try locked {
            try recoverStaging()
            let previous: Connection
            let pointer: Reference?
            do { pointer = try reference() }
            catch is DecodingError {
                guard connection.expectedPrevious == Connection(address: fallbackAddress, key: "").revision else {
                    throw LocalFailure("Pairing settings are damaged. Verify the address and device authorization.")
                }
                try commit(connection)
                return
            }
            if let pointer {
                do { previous = try read(pointer) }
                catch {
                    // After restore or loss of an item, an explicitly reauthenticated pairing
                    // can repair the pointer. A failed write still leaves it intact.
                    guard connection.expectedPrevious != nil else { throw error }
                    previous = pointer.offline
                }
            } else {
                previous = legacy
                // Preserve the ability to roll back to a different pre-upgrade configuration.
                if !previous.key.isEmpty && !previous.matches(connection) { try commit(previous) }
            }
            if let expected = connection.expectedPrevious, expected != previous.revision {
                throw LocalFailure("Settings changed during pairing. Verify the library and pair again.")
            }
            if previous.matches(connection), pointer != nil { return }
            try commit(connection)
        }
    }
}

struct Connection: Codable, Sendable {
    let address: String
    let key: String
    var identity: LibraryIdentity? = nil
    // Kept only in memory across the pairing HTTP request and any confirmation sheet.
    var expectedPrevious: Data? = nil
    enum CodingKeys: String, CodingKey { case address, key, identity }

    init(address: String, key: String, identity: LibraryIdentity? = nil, expectedPrevious: Data? = nil) {
        self.address = Self.origin(address)?.string ?? address
        self.key = key
        self.identity = identity
        self.expectedPrevious = expectedPrevious
    }

    private static func origin(_ value: String) -> URLComponents? {
        guard var parts = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              var host = parts.host?.lowercased(), !host.isEmpty, !host.contains("%"),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              ["", "/"].contains(parts.path), parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard !host.isEmpty else { return nil }
        if host.contains(":") {
            var address = in6_addr(), buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_pton(AF_INET6, host, &address) == 1,
                  inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
            host = "[" + String(cString: buffer) + "]"
        }
        parts.scheme = scheme
        parts.host = host
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        parts.path = ""
        return parts.url == nil ? nil : parts
    }

    private static func permitsLocalHTTP(_ hostname: String) -> Bool {
        let host = hostname.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host == "::1" { return true }
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let octets = withUnsafeBytes(of: v4.s_addr) { Array($0) }
            if octets[0] == 127 { return true }
            #if DEBUG
            return octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
                || (octets[0] == 192 && octets[1] == 168) || (octets[0] == 169 && octets[1] == 254)
            #endif
        }
        #if DEBUG
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            return bytes[0] & 0xfe == 0xfc || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
        }
        #endif
        return false
    }

    var revision: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Data(SHA256.hash(data: (try? encoder.encode(self)) ?? Data()))
    }
    fileprivate func matches(_ other: Connection) -> Bool {
        address == other.address && key == other.key && identity == other.identity
    }

    static var group: String { Bundle.main.object(forInfoDictionaryKey: "JXAppGroup") as? String ?? "" }
    fileprivate static func legacy(_ defaults: UserDefaults?, fallback: String) -> Connection {
        #if os(macOS)
        // The preview has no 2.x profile. An explicit preview connection lives in its own pointer.
        if MacRuntimeProfile.isPreview { return Connection(address: fallback, key: "") }
        #endif
        return Connection(address: defaults?.string(forKey: "server") ?? fallback,
                   key: defaults?.string(forKey: "pairingKey") ?? "",
                   identity: defaults?.data(forKey: "libraryIdentity").flatMap { try? JSONDecoder().decode(LibraryIdentity.self, from: $0) })
    }

    func ownsLegacyCookie(_ cookie: HTTPCookie) -> Bool {
        guard !key.isEmpty, let host = Self.origin(address)?.host else { return false }
        let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".[]")).lowercased()
        return cookie.name == "jx_device" && cookie.path == "/" && cookie.value == key
            && domain == host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }

    private static var fallback: String {
        #if os(macOS) || targetEnvironment(simulator)
        return "http://127.0.0.1:8765"
        #else
        return ""
        #endif
    }
    private static var preferences: UserDefaults? {
        #if os(iOS)
        #if JX_PRIVATE_PHONE
        return .standard
        #else
        return group.isEmpty ? nil : UserDefaults(suiteName: group)
        #endif
        #else
        return MacRuntimeProfile.preferences
        #endif
    }
    fileprivate static func configuration() throws -> PairingConfiguration {
        #if JX_PRIVATE_PHONE && os(iOS)
        let container = try LocalStore.phoneContainer()
        #elseif os(iOS)
        guard !group.isEmpty, let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            throw LocalFailure("Cannot access the App Group shared by the app and its share extension.")
        }
        #else
        let container = try LocalStore.applicationContainer()
        #endif
        guard let preferences else { throw LocalFailure("Cannot access pairing settings.") }
        return PairingConfiguration(directory: container.appendingPathComponent("Pairing", isDirectory: true),
                                    preferences: preferences, secrets: SystemPairingSecrets(accessGroup: group),
                                    fallbackAddress: fallback, removeLegacyCookie: { verified in
            guard let url = Self.origin(verified.address)?.url else { return }
            // The old pairing POST also received a Web session cookie. Only remove this exact,
            // verified native device token for its host. Other apps' registrations stay in place.
            let storage = HTTPCookieStorage.shared
            for cookie in storage.cookies(for: url) ?? [] where verified.ownsLegacyCookie(cookie) {
                storage.deleteCookie(cookie)
            }
        })
    }

    #if DEBUG
    private static var acceptanceConnection: Connection? {
        let env = ProcessInfo.processInfo.environment
        #if os(macOS)
        guard ["JX_ACCEPT_RECORDS", "JX_ACCEPT_CONTAINER", "JX_ACCEPT_URL", "JX_ACCEPT_TOKEN", "JX_ACCEPT_IDENTITY"]
            .contains(where: { env[$0] != nil }) else { return nil }
        guard let url = env["JX_ACCEPT_URL"], let key = env["JX_ACCEPT_TOKEN"],
              let raw = env["JX_ACCEPT_IDENTITY"], let target = try? JSONDecoder().decode(LibraryIdentity.self, from: Data(raw.utf8)) else {
            return Connection(address: fallback, key: "")
        }
        return Connection(address: url, key: key, identity: target)
        #elseif os(iOS) && !targetEnvironment(simulator)
        // Simulator fixtures share their dedicated simulated keychain. A fixture launched on
        // a real phone must not read or replace the person's production registration.
        if Bundle.main.bundleIdentifier?.hasSuffix(".probe") == true ||
            ["JX_ACCEPT_OWNER", "JX_ACCEPT_URL", "JX_ACCEPT_TOKEN"].contains(where: { env[$0] != nil }) {
            return Connection(address: "", key: "")
        }
        return nil
        #else
        return nil
        #endif
    }
    #endif

    static var current: Connection {
        #if DEBUG
        if let isolated = acceptanceConnection { return isolated }
        #endif
        if let configuration = try? configuration() { return configuration.current() }
        return legacy(preferences, fallback: fallback)
    }
    func pair(name: String) async throws -> Connection {
        let base = try endpoint()
        let previous = Self.current.revision
        var req=URLRequest(url:base.appendingPathComponent("api/pair"),timeoutInterval:10)
        req.httpMethod="POST"
        req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        req.httpBody=try JSONEncoder().encode(["name":name,"key":key])
        let (bytes,result)=try await PairedEndpoint.session.data(for:req)
        guard (result as? HTTPURLResponse)?.statusCode==200 else { throw LocalFailure("Pairing failed. Check the address and pairing code.") }
        struct Paired: Decodable { let token:String; let libraryId:String; let serverInstanceId:String }
        let paired=try JSONDecoder().decode(Paired.self,from:bytes)
        var check=URLRequest(url:base.appendingPathComponent("api/health"),timeoutInterval:8)
        check.setValue("Bearer "+paired.token,forHTTPHeaderField:"Authorization")
        let (health,response)=try await PairedEndpoint.session.data(for:check)
        guard (response as? HTTPURLResponse)?.statusCode==200 else { throw LocalFailure("Could not verify the library identity.") }
        let target=try JSONDecoder().decode(LibraryIdentity.self,from:health)
        guard target.libraryId==paired.libraryId && target.serverInstanceId==paired.serverInstanceId else { throw LocalFailure("The server identity changed.") }
        return Connection(address:address,key:paired.token,identity:target,expectedPrevious:previous)
    }
    func endpoint() throws -> URL {
        guard let parts = Self.origin(address), let host = parts.host, let url = parts.url else {
            throw LocalFailure("Enter the full Jianxiang server address.")
        }
        guard parts.scheme == "https" || Self.permitsLocalHTTP(host) else {
            throw LocalFailure("Remote servers require HTTPS. Check the address and reconnect. Your records are safe on this device.")
        }
        return url
    }

    func validate() throws { _ = try endpoint() }

    static func disconnect() throws {
        #if DEBUG
        guard acceptanceConnection == nil else { throw LocalFailure("An isolated connection cannot change personal pairing settings.") }
        #endif
        try configuration().disconnect()
    }

    func save() throws {
        #if DEBUG
        guard Self.acceptanceConnection == nil else {
            throw LocalFailure("An isolated test cannot save personal pairing settings.")
        }
        #endif
        try Self.configuration().save(self)
    }
}

struct LocalStore: Sendable {
    let root: URL
    private var fm: FileManager { .default }

    #if JX_PRIVATE_PHONE && os(iOS)
    // Same location as the signed 3.2.0 standalone build. Never infer the
    // storage mode from a temporarily unavailable group container.
    fileprivate static func phoneContainer() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            .appendingPathComponent("Jianxiang", isDirectory: true)
    }
    #endif

    private static func container() throws -> URL {
        #if JX_PRIVATE_PHONE && os(iOS)
        return try phoneContainer()
        #elseif os(iOS)
        guard !Connection.group.isEmpty, let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: Connection.group) else {
            throw LocalFailure("Cannot access shared files. Check App Group signing for the app and its share extension.")
        }
        return container
        #else
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["JX_ACCEPT_CONTAINER"] {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        #endif
        return try applicationContainer()
        #endif
    }

    // A queue scope pins the complete service identity: profile, library and server
    // instance together. A recycled library id on another instance must never share
    // a queue, and a later pairing never re-scopes the standalone store.
    static func scopeName(_ target: LibraryIdentity) throws -> String {
        guard UUID(uuidString: target.libraryId) != nil, UUID(uuidString: target.serverInstanceId) != nil else {
            throw LocalFailure("Invalid library ID.")
        }
        let profile = target.profile ?? "local"
        guard profile.range(of: #"^[A-Za-z0-9._-]{1,64}$"#, options: .regularExpression) != nil else {
            throw LocalFailure("The library name contains invalid characters.")
        }
        return profile + "-" + target.libraryId + "-" + target.serverInstanceId
    }

    static func withCaptureStore<T>(_ body: (LocalStore) throws -> T) throws -> T {
        let directory = try container()
        let configuration: PairingConfiguration
        #if DEBUG && os(macOS)
        if ProcessInfo.processInfo.environment["JX_ACCEPT_CONTAINER"] != nil {
            // Exercise pointer selection and locking in a private test domain.
            configuration = PairingConfiguration(directory: directory.appendingPathComponent("Pairing"),
                preferences: .standard, secrets: SystemPairingSecrets(accessGroup: nil), fallbackAddress: "")
        } else { configuration = try Connection.configuration() }
        #else
        configuration = try Connection.configuration()
        #endif
        return try configuration.withCaptureIdentity { identity in
            if let identity { return try body(boundStore(for: identity, in: directory)) }
            return try body(standalone(in: directory))
        }
    }

    static func open() throws -> LocalStore {
        #if DEBUG && os(macOS)
        if let path=ProcessInfo.processInfo.environment["JX_ACCEPT_RECORDS"] {return try LocalStore(root:URL(fileURLWithPath:path,isDirectory:true))}
        #endif
        let container = try container()
        guard let target=Connection.current.identity else { return try standalone(in: container) }
        return try boundStore(for: target, in: container)
    }

    // The independent store holds records captured before or without pairing. A
    // scope marker written by an older bound queue is left untouched: those records
    // stay readable here and are copied only by explicit user selection.
    static func standalone() throws -> LocalStore {
        try standalone(in: container())
    }

    private static func standalone(in container: URL) throws -> LocalStore {
        let local = try LocalStore(root: container.appendingPathComponent("Records", isDirectory: true))
        let marker = local.root.appendingPathComponent(".library-scope")
        if !FileManager.default.fileExists(atPath: marker.path) {
            do { try Data("local".utf8).write(to: marker, options: .withoutOverwriting) }
            catch let error as CocoaError where error.code == .fileWriteFileExists { }
        }
        if try String(contentsOf: marker, encoding: .utf8) == "local" { return local }
        // R2 could assign its original Records directory to the first connected library.
        // Preserve that directory for explicit import. Disconnected capture starts in a separate home.
        return try LocalStore(root: container.appendingPathComponent("Independent/Records", isDirectory: true))
    }

    static func boundStore(for target: LibraryIdentity, in container: URL? = nil) throws -> LocalStore {
        let scope = try scopeName(target)
        let base: URL
        if let container { base = container } else { base = try self.container() }
        let root = base.appendingPathComponent("Libraries", isDirectory: true)
            .appendingPathComponent(scope, isDirectory: true)
            .appendingPathComponent("Records", isDirectory: true)
        let store = try LocalStore(root: root)
        let marker = root.appendingPathComponent(".library-scope")
        if FileManager.default.fileExists(atPath: marker.path) {
            guard try String(contentsOf: marker, encoding: .utf8) == scope else {
                throw LocalFailure("This local queue belongs to another library.")
            }
        } else {
            try Data(scope.utf8).write(to: marker, options: .atomic)
        }
        return store
    }

    // Every bound queue stays readable so its records can be reviewed or merged explicitly.
    static func boundLibraries() throws -> [(scope: String, store: LocalStore)] {
        let base = try container()
        let parent = base.appendingPathComponent("Libraries", isDirectory: true)
        let scopes = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        var stores: [(scope: String, store: LocalStore)] = scopes.sorted().compactMap { scope in
            let root = parent.appendingPathComponent(scope, isDirectory: true)
                .appendingPathComponent("Records", isDirectory: true)
            guard (try? String(contentsOf: root.appendingPathComponent(".library-scope"), encoding: .utf8)) == scope,
                  let store = try? LocalStore(root: root) else { return nil }
            return (scope, store)
        }
        let old = base.appendingPathComponent("Records", isDirectory: true)
        if let scope = try? String(contentsOf: old.appendingPathComponent(".library-scope"), encoding: .utf8),
           scope != "local" {
            stores.append(("Previous library " + scope, try LocalStore(root: old)))
        }
        return stores
    }

    #if os(macOS)
    static func applicationContainer() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            .appendingPathComponent(MacRuntimeProfile.dataDirectory, isDirectory: true)
    }
    #endif

    init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for stage in try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:[.contentModificationDateKey]) where stage.lastPathComponent.hasPrefix(".staging-") {
            if let modified=try? stage.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate,
               modified < Date().addingTimeInterval(-86400) {try? FileManager.default.removeItem(at:stage)}
        }
    }

    func file(_ record: LocalRecord, _ name: String) -> URL {
        root.appendingPathComponent(record.id).appendingPathComponent(name)
    }

    func records() throws -> [LocalRecord] {
        let dirs = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        return try dirs.map { directory in
            let row = try JSONDecoder().decode(LocalRecord.self, from: Data(contentsOf: directory.appendingPathComponent("record.json")))
            guard UUID(uuidString: row.id) != nil, row.id == directory.lastPathComponent else {
                throw LocalFailure("The record ID does not match its local folder.")
            }
            return row
        }.sorted { $0.capturedAt > $1.capturedAt }
    }

    private func save(kind: String, source: String, text: String? = nil, url: String? = nil,
                      original: URL? = nil, mime: String? = nil, filename: String? = nil, id: String = UUID().uuidString.lowercased()) throws -> LocalRecord {
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let record = LocalRecord(id: id, kind: kind, capturedAt: stamp.string(from: Date()), source: source,
                                 text: text, url: url, mime: mime, filename: filename)
        // Readers can only see a completed directory, even if the extension is dismissed mid-copy.
        let stage = root.appendingPathComponent(".staging-" + id, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        if let original { try fm.copyItem(at: original, to: stage.appendingPathComponent("original")) }
        try JSONEncoder().encode(record).write(to: stage.appendingPathComponent("record.json"), options: .atomic)
        for name in original == nil ? ["record.json"] : ["original","record.json"] {
            let handle=try FileHandle(forWritingTo:stage.appendingPathComponent(name))
            do {try handle.synchronize();try handle.close()} catch {try? handle.close();throw error}
        }
        try fm.moveItem(at: stage, to: root.appendingPathComponent(id, isDirectory: true))
        return record
    }

    func image(from url: URL, mime: String, name: String, source: String) throws -> LocalRecord {
        try save(kind: "image", source: source, original: url, mime: mime, filename: name)
    }

    func link(_ url: URL, source: String) throws -> LocalRecord {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil,
              url.user == nil, url.password == nil else { throw LocalFailure("No valid web link found.") }
        return try save(kind: "link", source: source, url: url.absoluteString)
    }

    func thought(_ text: String, source: String = "Mac Quick Capture", id: String = UUID().uuidString.lowercased()) throws -> LocalRecord {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LocalFailure("Write something first.") }
        guard text.count <= 100000 else { throw LocalFailure("Notes can contain up to 100,000 characters.") }
        let prior=root.appendingPathComponent(id).appendingPathComponent("record.json")
        if fm.fileExists(atPath:prior.path) {
            let record=try JSONDecoder().decode(LocalRecord.self,from:Data(contentsOf:prior))
            guard record.kind=="thought",record.text==text else { throw LocalFailure("This record ID already belongs to a different note.") }
            return record
        }
        return try save(kind:"thought",source:source,text:text,id:id)
    }

    // Composite capture: manifest + every selected original are fsynced inside a
    // hidden staging directory and published with one directory rename. A crash at
    // any point leaves either nothing visible or a complete, readable record. After
    // the rename the record, the persisted commit and every original are read back
    // from the final path; a failed readback never reports success.
    func item(_ drafts: [ItemPartDraft], source: String, id: String = UUID().uuidString.lowercased(),
              allowUndo: Bool = false) throws -> LocalRecord {
        guard !drafts.isEmpty, drafts.count <= 40 else { throw LocalFailure("Choose what to save together.") }
        guard UUID(uuidString: id) != nil, !source.isEmpty, source.count <= 100,
              Set(drafts.map { $0.part.id }).count == drafts.count,
              Set(drafts.map { $0.part.position }).count == drafts.count,
              drafts.allSatisfy({ UUID(uuidString: $0.part.id) != nil && $0.part.position >= 0 }) else {
            throw LocalFailure("Invalid record ID, part position or source.")
        }
        let destination = root.appendingPathComponent(id, isDirectory: true)
        if fm.fileExists(atPath: destination.appendingPathComponent("record.json").path) {
            // A resubmission under the same id must carry identical content; the stored
            // commit already pins the operation id, so the retry reuses it instead of
            // duplicating or overwriting the record.
            let record = try JSONDecoder().decode(LocalRecord.self, from: Data(contentsOf: destination.appendingPathComponent("record.json")))
            guard record.id == id, record.kind == "item", record.source.utf8.elementsEqual(source.utf8) else {
                throw LocalFailure("Another record uses this ID.")
            }
            let stored = try itemCommit(record)
            guard stored.manifest.count == drafts.count else { throw LocalFailure("Another set of files uses this record ID.") }
            for draft in drafts {
                guard let part = stored.manifest.first(where: { $0.id == draft.part.id }),
                      part.kind == draft.part.kind, part.position == draft.part.position,
                      part.text?.data(using: .utf8) == draft.part.text?.data(using: .utf8), part.url == draft.part.url,
                      part.filename == draft.part.filename else {
                    throw LocalFailure("Another set of files uses this record ID.")
                }
                if let digest = part.digest {
                    guard let file = draft.file, try checksum(file) == digest else {
                        throw LocalFailure("The file does not match its saved checksum.")
                    }
                }
            }
            try verifyItem(record, commit: stored)
            return record
        }
        var seen = Set<String>()
        var positions = Set<Int>()
        var manifest: [ItemPart] = []
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let captured = stamp.string(from: Date())
        let stage = root.appendingPathComponent(".staging-" + id + "-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        let folder = stage.appendingPathComponent("parts", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        var written: [URL] = []
        for var draft in drafts.sorted(by: { $0.part.position < $1.part.position }) {
            guard seen.insert(draft.part.id).inserted, positions.insert(draft.part.position).inserted else {
                throw LocalFailure("Duplicate part ID or position.")
            }
            switch draft.part.kind {
            case "text":
                guard let text = draft.part.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      text.utf8.count <= 200000 else { throw LocalFailure("The text is empty or too long.") }
            case "link":
                guard let address = draft.part.url.flatMap({ URL(string: $0) }),
                      ["http", "https"].contains(address.scheme?.lowercased() ?? ""),
                      address.host != nil, address.user == nil, address.password == nil else {
                    throw LocalFailure("Invalid URL in a link.")
                }
            case "image", "pdf", "file":
                guard let file = draft.file else { throw LocalFailure("Missing attachment.") }
                let target = folder.appendingPathComponent(draft.part.id)
                let sourceFile = file.resolvingSymlinksInPath()
                let info = try sourceFile.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard info.isRegularFile == true, let size = info.fileSize, size > 0, size <= 100 * 1024 * 1024 else {
                    throw LocalFailure("Select a nonempty file up to 100 MB.")
                }
                try fm.copyItem(at: sourceFile, to: target)
                written.append(target)
                draft.part.digest = try checksum(target)
            default:
                throw LocalFailure("Unsupported part type.")
            }
            manifest.append(draft.part)
        }
        let record = LocalRecord(id: id, kind: "item", capturedAt: captured, source: source)
        try JSONEncoder().encode(record).write(to: stage.appendingPathComponent("record.json"), options: .atomic)
        let commit = ItemCommit(operationId: UUID().uuidString.lowercased(), baseVersion: 0,
                                source: source, captured_at: captured, manifest: manifest)
        try JSONEncoder().encode(commit).write(to: stage.appendingPathComponent("commit.json"), options: .atomic)
        for name in written + [stage.appendingPathComponent("record.json"), stage.appendingPathComponent("commit.json")] {
            let handle = try FileHandle(forWritingTo: name)
            do { try handle.synchronize(); try handle.close() } catch { try? handle.close(); throw error }
        }
        // Publish the hold atomically with the record so even an already-running
        // sync cannot upload a record while Undo is being offered.
        if allowUndo {
            try JSONEncoder().encode(Date().addingTimeInterval(6)).write(to: stage.appendingPathComponent(".undo-until"))
        }
        do { try fm.moveItem(at: stage, to: destination) }
        catch {
            // A simultaneous extension/app retry can win publication. Validate its actual contents.
            guard fm.fileExists(atPath: destination.appendingPathComponent("record.json").path) else { throw error }
            return try item(drafts, source: source, id: id, allowUndo: allowUndo)
        }
        try verifyItem(record, commit: commit)
        return record
    }

    // The published record is authoritative: record, persisted commit and each
    // original's SHA-256 are read back from the final path and must agree exactly.
    func verifyItem(_ record: LocalRecord, commit: ItemCommit) throws {
        guard UUID(uuidString: record.id) != nil, (1...40).contains(commit.manifest.count),
              Set(commit.manifest.map { $0.id }).count == commit.manifest.count,
              Set(commit.manifest.map { $0.position }).count == commit.manifest.count,
              commit.manifest.allSatisfy({ UUID(uuidString: $0.id) != nil && $0.position >= 0 &&
                  (["image","pdf","file"].contains($0.kind) ? $0.digest?.count == 64 : ["text","link"].contains($0.kind) && $0.digest == nil) }) else {
            throw LocalFailure("The manifest contains an invalid part or checksum.")
        }
        let stored = try JSONDecoder().decode(LocalRecord.self, from: Data(contentsOf: file(record, "record.json")))
        guard stored == record, commit.source == record.source, commit.captured_at == record.capturedAt,
              UUID(uuidString: commit.operationId) != nil else {
            throw LocalFailure("The local record differs from what you saved.")
        }
        let readback = try itemCommit(record)
        guard readback.operationId == commit.operationId, readback.baseVersion == commit.baseVersion,
              readback.source == commit.source, readback.captured_at == commit.captured_at,
              readback.manifest == commit.manifest else {
            throw LocalFailure("The local manifest differs from what you saved.")
        }
        for part in readback.manifest where part.digest != nil {
            guard try checksum(file(record, "parts/" + part.id)) == part.digest else {
                throw LocalFailure("Missing or altered file.")
            }
        }
    }

    // Explicit merge of user-selected records from the standalone store or another
    // bound queue. Stable ids and original bytes are preserved exactly; sync state
    // never travels across scopes. Repeating a selection is a no-op, and a different
    // record under the same id refuses to overwrite.
    func merge(_ ids: [String], from source: LocalStore) throws -> [String] {
        var merged: [String] = []
        for id in ids {
            guard UUID(uuidString: id) != nil else { throw LocalFailure("Invalid source record ID.") }
            let origin = source.root.appendingPathComponent(id, isDirectory: true)
            let record = try JSONDecoder().decode(LocalRecord.self, from: Data(contentsOf: origin.appendingPathComponent("record.json")))
            guard record.id == id else { throw LocalFailure("Merge stopped because the record ID differs.") }
            if record.kind == "item" { try source.verifyItem(record, commit: source.itemCommit(record)) }
            else { try source.verifyLegacy(record) }
            let target = root.appendingPathComponent(id, isDirectory: true)
            if fm.fileExists(atPath: target.appendingPathComponent("record.json").path) {
                guard try mergedIdentically(origin, target) else {
                    throw LocalFailure("A different record already uses this ID. Both originals were kept.")
                }
                try SourceCopy.merge(id, from: source, to: self, stage: nil)
                continue
            }
            let stage = root.appendingPathComponent(".staging-" + id + "-" + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: stage, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: stage) }
            var written: [URL] = []
            for name in try fm.subpathsOfDirectory(atPath: origin.path) {
                let last = (name as NSString).lastPathComponent
                guard !last.hasPrefix("."), !last.hasSuffix(".ack"),
                      last != "conflict-id", last != "sync-problem" else { continue }
                let from = origin.appendingPathComponent(name)
                var directory = ObjCBool(false)
                guard fm.fileExists(atPath: from.path, isDirectory: &directory), !directory.boolValue else { continue }
                guard try from.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                    throw LocalFailure("The path must point to a regular file in the library.")
                }
                let into = stage.appendingPathComponent(name)
                try fm.createDirectory(at: into.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: from, to: into)
                written.append(into)
            }
            for name in written {
                let handle = try FileHandle(forWritingTo: name)
                do { try handle.synchronize(); try handle.close() } catch { try? handle.close(); throw error }
            }
            guard try mergedIdentically(origin, stage) else { throw LocalFailure("The copied original could not be verified.") }
            try SourceCopy.merge(id, from: source, to: self, stage: stage)
            try fm.moveItem(at: stage, to: target)
            merged.append(id)
        }
        return merged
    }

    func verifyLegacy(_ record: LocalRecord) throws {
        switch record.kind {
        case "image", "text":
            let original = file(record, "original")
            let properties = try original.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard properties.isRegularFile == true, properties.isSymbolicLink != true, (properties.fileSize ?? 0) > 0 else {
                throw LocalFailure("This earlier record is missing its original file.")
            }
            let digest = try checksum(original)
            if record.kind == "text" {
                guard let text = record.text, Self.sha256(Data(text.utf8)) == digest else { throw LocalFailure("The earlier note differs from the original file.") }
            }
        case "thought":
            guard let text = record.text, !text.isEmpty else { throw LocalFailure("This earlier note is missing its text.") }
        case "link":
            guard let address = record.url.flatMap(URL.init(string:)), ["http", "https"].contains(address.scheme?.lowercased() ?? ""),
                  address.host != nil else { throw LocalFailure("This earlier bookmark is missing its URL.") }
        default:
            throw LocalFailure("Could not verify the earlier format. The source record is intact.")
        }
    }

    private func mergedIdentically(_ origin: URL, _ target: URL) throws -> Bool {
        for name in try fm.subpathsOfDirectory(atPath: origin.path) {
            let last = (name as NSString).lastPathComponent
            guard !last.hasPrefix("."), !last.hasSuffix(".ack"),
                  last != "conflict-id", last != "sync-problem" else { continue }
            let from = origin.appendingPathComponent(name)
            var directory = ObjCBool(false)
            guard fm.fileExists(atPath: from.path, isDirectory: &directory), !directory.boolValue else { continue }
            let into = target.appendingPathComponent(name)
            guard fm.fileExists(atPath: into.path), try checksum(from) == checksum(into) else { return false }
        }
        return true
    }

    // Canonical SHA-256 of a committed manifest, byte-identical to the service's
    // json.dumps(sort_keys=True, ensure_ascii=False, separators=(",",":")) packing.
    static func manifestHash(_ manifest: [ItemPart]) -> String {
        var body = "["
        for (index, part) in manifest.sorted(by: { ($0.position, $0.id.lowercased()) < ($1.position, $1.id.lowercased()) }).enumerated() {
            if index > 0 { body += "," }
            body += "{\"digest\":" + jsonField(part.digest)
                + ",\"filename\":" + jsonField(part.filename)
                + ",\"id\":" + jsonField(part.id.lowercased())
                + ",\"kind\":" + jsonField(part.kind)
                + ",\"position\":" + String(part.position)
                + ",\"text\":" + jsonField(part.text)
                + ",\"url\":" + jsonField(part.url) + "}"
        }
        body += "]"
        return sha256(Data(body.utf8))
    }

    private static func jsonField(_ value: String?) -> String {
        guard let value else { return "null" }
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x09: out += "\\t"
            case 0x0A: out += "\\n"
            case 0x0C: out += "\\f"
            case 0x0D: out += "\\r"
            case 0x00...0x1F: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func itemManifest(_ record: LocalRecord) throws -> [ItemPart] {
        try JSONDecoder().decode(ItemCommit.self, from: Data(contentsOf: file(record, "commit.json"))).manifest
    }

    func itemCommit(_ record: LocalRecord) throws -> ItemCommit {
        try JSONDecoder().decode(ItemCommit.self, from: Data(contentsOf: file(record, "commit.json")))
    }

    func externalText(_ text:String, source:String) throws -> LocalRecord {
        guard !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, text.utf8.count<=400000 else { throw LocalFailure("The shared text is empty or too long.") }
        let tmp=root.appendingPathComponent(".text-"+UUID().uuidString)
        defer { try? fm.removeItem(at:tmp) }
        try Data(text.utf8).write(to:tmp)
        return try save(kind:"text",source:source,text:text,original:tmp,mime:"text/plain",filename:"Shared Text.txt")
    }

    func saveClue(_ record:LocalRecord,text:String) throws {
        guard text.count<=2000 else { throw LocalFailure("Hints can contain up to 2,000 characters.") }
        let id=UUID().uuidString.lowercased()
        let path=file(record,".clue.lock")
        let fd=Darwin.open(path.path,O_RDWR|O_CREAT,0o600)
        guard fd>=0 else { throw LocalFailure("Cannot save this hint.") }
        defer { Darwin.close(fd) }
        guard flock(fd,LOCK_EX)==0 else { throw LocalFailure("Another operation is writing the hint.") }
        let ops=try clueOperations(record)
        if ops.last?.changes["clue"]==text { return }
        let version=(ops.last?.baseVersion ?? 0)+1
        let op=ClueOperation(operationId:id,baseVersion:version,changes:["clue":text])
        try JSONEncoder().encode(op).write(to:file(record,String(format:"clue-%010d-",version)+id+".json"),options:.atomic)
    }
    func clueOperations(_ record:LocalRecord) throws -> [ClueOperation] {
        let dir=root.appendingPathComponent(record.id)
        return try fm.contentsOfDirectory(atPath:dir.path).filter{$0.hasPrefix("clue-") && $0.hasSuffix(".json")}.sorted().map {
            try JSONDecoder().decode(ClueOperation.self,from:Data(contentsOf:dir.appendingPathComponent($0)))
        }
    }
    func checksum(_ url:URL) throws -> String {
        let file=try FileHandle(forReadingFrom:url)
        defer { try? file.close() }
        var sha=SHA256()
        while let bytes=try file.read(upToCount:65536),!bytes.isEmpty { sha.update(data:bytes) }
        return sha.finalize().map {String(format:"%02x",$0)}.joined()
    }
    func recognized(_ record: LocalRecord) -> Recognition? {
        guard let data = try? Data(contentsOf: file(record, "ocr.json")) else { return nil }
        return try? JSONDecoder().decode(Recognition.self, from: data)
    }

    func recognizeIfNeeded(_ record: LocalRecord) throws -> Recognition {
        if let known = recognized(record) { return known }
        let result = BookOCR.read(file(record, "original"))
        try JSONEncoder().encode(result).write(to: file(record, "ocr.json"), options: .atomic)
        return result
    }

    func confirmedTitle(_ record: LocalRecord) -> String? {
        try? String(contentsOf: file(record, "title"), encoding: .utf8)
    }

    func confirm(_ record: LocalRecord, title: String) throws {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 240 else { throw LocalFailure("Enter a book title between 1 and 240 characters.") }
        // A local confirmation is immutable. Later edits belong to the shared card in the library.
        let temp = file(record, ".title-" + UUID().uuidString)
        defer { try? fm.removeItem(at: temp) }
        try Data(title.utf8).write(to: temp)
        do { try fm.linkItem(at: temp, to: file(record, "title")) }
        catch { if confirmedTitle(record) != title { throw error } }
    }

    func acknowledged(_ record: LocalRecord, _ part: String) -> Bool {
        fm.fileExists(atPath: file(record, part + ".ack").path)
    }

    func acknowledge(_ record: LocalRecord, _ part: String) throws {
        try Data().write(to: file(record, part + ".ack"), options: .atomic)
    }

    func undoDeadline(_ record: LocalRecord) -> Date? {
        guard record.isQuickCapture,
              let data = try? Data(contentsOf: file(record, ".undo-until")) else { return nil }
        return try? JSONDecoder().decode(Date.self, from: data)
    }

    func readyToSync(_ record: LocalRecord) -> Bool {
        if let until = undoDeadline(record), until > Date() { return false }
        return pending(record)
    }

    func pending(_ record: LocalRecord) -> Bool {
        if record.kind == "item" {
            guard let manifest = try? itemManifest(record) else { return true }
            return !acknowledged(record, "commit")
                || manifest.contains { $0.digest != nil && !acknowledged(record, "part-" + $0.id) }
        }
        return ((try? clueOperations(record)) ?? []).contains { !acknowledged(record,$0.operationId) }
        || !acknowledged(record, "record")
        || (recognized(record) != nil && !acknowledged(record, "ocr"))
        || (confirmedTitle(record) != nil && !acknowledged(record, "title"))
    }
}
