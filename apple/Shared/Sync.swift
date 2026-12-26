import Foundation
import Network
import Darwin

struct SyncHTTP: LocalizedError {
    struct Missing: Decodable { let id: String; let digest: String }
    let status:Int
    let retryAfter:TimeInterval
    var conflict:String? = nil
    var missing: [Missing] = []
    var operation: String? = nil
    var errorDescription:String? {
        switch status {
        case 401: return "Pair this device again to restore access. Your files are safe here."
        case 409: return "Library or version conflict. Review pending records."
        default: return "Server returned "+String(status)+". Your record is safe on this device."
        }
    }
}

actor SyncEngine {
    private var active = false
    private var requestedAgain = false
    private(set) var minimumDelay:TimeInterval = 0
    private(set) var needsPairing=false
    private var rejectedPairing: Data?
    private let session: URLSession
    init(session: URLSession = PairedEndpoint.session) { self.session = session }

    func flush(_ store: LocalStore, connection: Connection) async -> String? {
        guard !active else { requestedAgain = true; return nil }
        guard let records=try? store.records() else {return "Cannot read the local record. Keep the library folder intact."}
        guard records.contains(where:store.readyToSync) else {return nil}
        needsPairing = false
        minimumDelay = 0
        guard let target = connection.identity, !target.libraryId.isEmpty, !target.serverInstanceId.isEmpty,
              !connection.key.isEmpty else {
            needsPairing = true
            #if os(iOS)
            return connection.identity == nil
                ? "Saved on this iPhone. This library isn’t synced."
                : "Saved on this iPhone. Reconnect to your Mac to sync."
            #else
            return "Waiting to reconnect to your paired library. Your files are safe here."
            #endif
        }
        do { try connection.validate() }
        catch { needsPairing = true; return error.localizedDescription }
        let revision = connection.revision
        if rejectedPairing == revision {
            needsPairing = true
            return "Verify device access and the selected library. Your files are safe here."
        }
        let lock=Darwin.open(store.root.appendingPathComponent(".sync.lock").path,O_RDWR|O_CREAT,0o600)
        guard lock>=0 else {return "Cannot write the sync lock. Your files are safe here."}
        defer {Darwin.close(lock)}
        guard flock(lock,LOCK_EX|LOCK_NB)==0 else {return nil}
        let scope: String
        do { scope = try LocalStore.scopeName(target) }
        catch { needsPairing = true; return "Invalid library ID. Your files are safe here." }
        guard (try? String(contentsOf:store.root.appendingPathComponent(".library-scope"),encoding:.utf8)) == scope else {
            needsPairing = true
            return "Uploads paused because this queue belongs to another library."
        }
        active = true
        defer { active = false }
        do {
            try await verifyEndpoint(connection, target: target)
            rejectedPairing = nil
        } catch {
            if let issue = error as? SyncHTTP {
                minimumDelay = issue.retryAfter
                if [401, 403, 409].contains(issue.status) {
                    rejectedPairing = revision
                    needsPairing = true
                }
                if issue.status == 409 { return "The library or server changed. Verify the connection. Your files are safe here." }
            }
            return error.localizedDescription
        }
        var failure: String?
        repeat {
            requestedAgain = false
            do {
                for record in try store.records().reversed() where store.readyToSync(record) {
                    let blocked=store.file(record,"sync-problem")
                    if let message=try? String(contentsOf:blocked,encoding:.utf8) {
                        if let op=try? String(contentsOf:store.file(record,"conflict-id"),encoding:.utf8),
                           (try? await resolved(op,record:record,connection:connection)) == true {
                            try store.acknowledge(record,op)
                            try FileManager.default.removeItem(at:blocked)
                            try? FileManager.default.removeItem(at:store.file(record,"conflict-id"))
                        } else {failure=message;continue}
                    }
                    do { try await send(record, from: store, connection: connection) }
                    catch {
                        failure = error.localizedDescription
                        if let issue=error as? SyncHTTP {
                            if issue.status==401 {needsPairing=true;rejectedPairing=revision}
                            if let op=issue.conflict {try? Data(op.utf8).write(to:store.file(record,"conflict-id"),options:.atomic)}
                            minimumDelay=max(minimumDelay,issue.retryAfter)
                            if [400,403,409,413,415,422].contains(issue.status) {
                                try? Data((issue.errorDescription ?? "Review this record.").utf8).write(to:blocked,options:.atomic)
                            }
                            if issue.status==401 || issue.status==429 || issue.status>=500 {break}
                        }
                        if error is URLError { break }
                    }
                }
            } catch { failure = error.localizedDescription }
        } while requestedAgain && failure == nil
        return failure
    }

    private func verifyEndpoint(_ connection: Connection, target: LibraryIdentity) async throws {
        let base = try connection.endpoint()
        var request = URLRequest(url: base.appendingPathComponent("api/health"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("Bearer " + connection.key, forHTTPHeaderField: "Authorization")
        request.setValue(target.libraryId, forHTTPHeaderField: "X-JX-Library")
        request.setValue(target.serverInstanceId, forHTTPHeaderField: "X-JX-Instance")
        let (data, response) = try await session.data(for: request, delegate: PairedEndpoint.shared)
        let http = response as? HTTPURLResponse
        guard http?.statusCode == 200 else {
            throw SyncHTTP(status: http?.statusCode ?? 0,
                           retryAfter: TimeInterval(http?.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 0)
        }
        let live = try JSONDecoder().decode(LibraryIdentity.self, from: data)
        guard live.libraryId == target.libraryId, live.serverInstanceId == target.serverInstanceId,
              target.profile == nil || live.profile == target.profile else {
            throw SyncHTTP(status: 409, retryAfter: 0)
        }
    }

    private func resolved(_ op:String,record:LocalRecord,connection:Connection) async throws -> Bool {
        let base = try connection.endpoint()
        var request=URLRequest(url:base.appendingPathComponent("api/operations/"+op),timeoutInterval:8)
        request.setValue("Bearer "+connection.key,forHTTPHeaderField:"Authorization")
        if let target=connection.identity {
            request.setValue(target.libraryId,forHTTPHeaderField:"X-JX-Library")
            request.setValue(target.serverInstanceId,forHTTPHeaderField:"X-JX-Instance")
        }
        let (data,response)=try await session.data(for:request,delegate:PairedEndpoint.shared)
        guard (response as? HTTPURLResponse)?.statusCode==200 else {return false}
        struct Result:Decodable {let id:String?;let entity:String?;let resolved:String?;let libraryId:String?;let serverInstanceId:String?}
        let result=try JSONDecoder().decode(Result.self,from:data)
        return result.id==op && result.entity==record.id && result.resolved != nil &&
            result.libraryId == connection.identity?.libraryId && result.serverInstanceId == connection.identity?.serverInstanceId
    }

    // Only the operation log itself can settle an unclear outcome: the stored result
    // must name the same operation, entity and manifest digest before the queue entry
    // is acknowledged. A recorded conflict keeps the local original untouched.
    private enum OperationCheck { case landed, absent }
    private func inspectOperation(_ op: String, entity: String, kind: String, version: Int, manifestHash: String?,
                                  connection: Connection) async throws -> OperationCheck {
        struct Receipt: Decodable {
            let id: String
            let entity: String
            let kind: String
            let libraryId: String
            let serverInstanceId: String
            let version: Int?
            let manifest_hash: String?
            let result: Result?
            struct Result: Decodable {
                let id: String?
                let operationId: String?
                let version: Int?
                let manifest_hash: String?
                let conflict: String?
            }
        }
        let base = try connection.endpoint()
        var request = URLRequest(url: base.appendingPathComponent("api/operations/" + op), timeoutInterval: 8)
        request.setValue("Bearer " + connection.key, forHTTPHeaderField: "Authorization")
        if let target = connection.identity {
            request.setValue(target.libraryId, forHTTPHeaderField: "X-JX-Library")
            request.setValue(target.serverInstanceId, forHTTPHeaderField: "X-JX-Instance")
        }
        let (data, response) = try await session.data(for: request, delegate: PairedEndpoint.shared)
        let http = response as? HTTPURLResponse
        if http?.statusCode == 404 { return .absent }
        guard http?.statusCode == 200 else {
            throw SyncHTTP(status: http?.statusCode ?? 0, retryAfter: TimeInterval(http?.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 0)
        }
        let receipt = try JSONDecoder().decode(Receipt.self, from: data)
        guard receipt.id == op, receipt.entity == entity, receipt.kind == kind,
              receipt.libraryId == connection.identity?.libraryId,
              receipt.serverInstanceId == connection.identity?.serverInstanceId else {
            throw LocalFailure("The receipt belongs to a different library or record. Your upload is still queued.")
        }
        if receipt.result?.conflict == op { throw SyncHTTP(status: 409, retryAfter: 0, conflict: op) }
        guard receipt.version == version, manifestHash == nil || receipt.manifest_hash == manifestHash else {
            throw LocalFailure("The version or checksum differs. Your upload is still queued.")
        }
        return .landed
    }

    private func send(_ item: LocalRecord, from store: LocalStore, connection: Connection) async throws {
        func put(_ path: String, query: [URLQueryItem] = [], json: Data? = nil, upload: URL? = nil,
                 method:String="PUT", mime:String?=nil, expect:(id:String,digest:String)?=nil) async throws -> Data {
            try Task.checkCancellation()
            let base = try connection.endpoint()
            guard var parts = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)
            else { throw LocalFailure("Check the server address.") }
            parts.queryItems = query.isEmpty ? nil : query
            // The HTTP query parser treats an unescaped + as a space, including inside a shared URL.
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let url = parts.url else { throw LocalFailure("Invalid server address.") }
            var request = URLRequest(url: url, timeoutInterval: 12)
            request.httpMethod = method
            if let identity=connection.identity {
                request.setValue(identity.libraryId,forHTTPHeaderField:"X-JX-Library")
                request.setValue(identity.serverInstanceId,forHTTPHeaderField:"X-JX-Instance")
            }
            if !connection.key.isEmpty { request.setValue("Bearer " + connection.key, forHTTPHeaderField: "Authorization") }
            let response: URLResponse
            let data:Data
            if let upload {
                request.setValue(mime ?? item.mime, forHTTPHeaderField: "Content-Type")
                (data, response) = try await session.upload(for: request, fromFile: upload, delegate: PairedEndpoint.shared)
            } else {
                if let json {
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.httpBody = json
                }
                (data, response) = try await session.data(for: request, delegate: PairedEndpoint.shared)
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                struct ErrorBody:Decodable {
                    let conflict:String?; let item:String?; let operationId:String?
                    let libraryId:String?; let serverInstanceId:String?; let missing:[SyncHTTP.Missing]?
                }
                let problem = try? JSONDecoder().decode(ErrorBody.self, from: data)
                let sameScope = problem?.item == item.id && problem?.libraryId == connection.identity?.libraryId &&
                    problem?.serverInstanceId == connection.identity?.serverInstanceId
                throw SyncHTTP(status:status,retryAfter:TimeInterval((response as? HTTPURLResponse)?.value(forHTTPHeaderField:"Retry-After") ?? "") ?? 0,
                               conflict:problem?.conflict, missing:sameScope ? problem?.missing ?? [] : [], operation:problem?.operationId)
            }
            if let upload {
                struct Receipt:Decodable {let id:String;let digest:String;let item_id:String?}
                let receipt=try JSONDecoder().decode(Receipt.self,from:data)
                let wanted = try expect ?? (id:item.id, digest:store.checksum(upload))
                guard receipt.id==wanted.id,receipt.digest==wanted.digest else {throw LocalFailure("File verification failed. Your upload is still queued.")}
                if expect != nil, receipt.item_id != item.id { throw LocalFailure("The file receipt belongs to a different record.") }
            }
            return data
        }

        if item.kind == "item" {
            let commit = try store.itemCommit(item)
            try store.verifyItem(item, commit: commit)
            let wanted = LocalStore.manifestHash(commit.manifest)
            let version = commit.baseVersion + 1
            func alreadyCommitted() async throws -> Bool {
                try await inspectOperation(commit.operationId, entity: item.id, kind: "items", version: version,
                                           manifestHash: wanted, connection: connection) == .landed
            }
            // Look up the stable operation before any resend, including uncertain retries after restart.
            if try await alreadyCommitted() {
                for part in commit.manifest where part.digest != nil { try store.acknowledge(item, "part-" + part.id) }
                try store.acknowledge(item, "commit")
                return
            }
            for part in commit.manifest where part.digest != nil && !store.acknowledged(item, "part-" + part.id) {
                _ = try await put("api/items/" + item.id + "/parts/" + part.id,
                              query: [URLQueryItem(name: "kind", value: part.kind),
                                      URLQueryItem(name: "position", value: String(part.position)),
                                      URLQueryItem(name: "filename", value: part.filename ?? "")],
                              upload: store.file(item, "parts/" + part.id), mime: part.mime ?? "application/octet-stream",
                              expect: (id: part.id, digest: part.digest!))
                try store.acknowledge(item, "part-" + part.id)
            }
            if !store.acknowledged(item, "commit") {
                do {
                    let data = try await put("api/items/" + item.id + "/commits",
                                             json: JSONEncoder().encode(commit), method: "POST")
                    struct Receipt: Decodable {
                        let id:String; let version:Int; let manifest_hash:String; let operationId:String
                        let libraryId:String; let serverInstanceId:String
                    }
                    let receipt = try JSONDecoder().decode(Receipt.self, from: data)
                    guard receipt.id == item.id, receipt.operationId == commit.operationId,
                          receipt.version == version, receipt.manifest_hash == wanted,
                          receipt.libraryId == connection.identity?.libraryId,
                          receipt.serverInstanceId == connection.identity?.serverInstanceId else {
                        throw LocalFailure("The receipt differs from the local manifest. Your files are safe here.")
                    }
                } catch let issue as SyncHTTP {
                    guard issue.status == 422, issue.operation == commit.operationId, !issue.missing.isEmpty,
                          issue.missing.allSatisfy({ missing in commit.manifest.contains { $0.id == missing.id && $0.digest == missing.digest } }) else { throw issue }
                    for part in issue.missing {
                        let ack = store.file(item, "part-" + part.id + ".ack")
                        if FileManager.default.fileExists(atPath: ack.path) { try FileManager.default.removeItem(at: ack) }
                    }
                    throw LocalFailure("Some files are missing on the server. Jianxiang will retry from this device.")
                } catch {
                    if try await !alreadyCommitted() { throw error }
                }
                try store.acknowledge(item, "commit")
            }
            return
        }
        let capture = "api/captures/" + item.id
        if !store.acknowledged(item, "record") {
            if item.kind == "thought" {
                let json = try JSONEncoder().encode(["text": item.text ?? "", "captured_at": item.capturedAt, "source": item.source])
                let data = try await put("api/thoughts/" + item.id, json: json)
                struct Echo: Decodable { let id:String?; let text:String? }
                let echo = try JSONDecoder().decode(Echo.self, from: data)
                guard echo.id == item.id, echo.text == (item.text ?? "") else {
                    throw LocalFailure("The server returned different text. Your local files are intact.")
                }
            } else {
                var query = ["kind": item.kind, "source": item.source, "captured_at": item.capturedAt]
                query["url"] = item.url
                query["filename"] = item.filename
                let data = try await put(capture, query: query.map { URLQueryItem(name: $0.key, value: $0.value) },
                              upload: (item.kind == "image" || item.kind == "text") ? store.file(item, "original") : nil)
                struct Echo: Decodable { let id:String?; let kind:String?; let url:String? }
                let echo = try JSONDecoder().decode(Echo.self, from: data)
                guard echo.id == item.id, echo.kind == item.kind,
                      item.kind != "link" || echo.url == item.url else {
                    throw LocalFailure("The server returned different file data. Your local files are intact.")
                }
            }
            try store.acknowledge(item, "record")
        }
        if let ocr = store.recognized(item), !store.acknowledged(item, "ocr") {
            let data = try await put(capture + "/ocr", json: JSONEncoder().encode(ocr))
            struct Echo: Decodable { let id:String? }
            guard try JSONDecoder().decode(Echo.self, from: data).id == item.id else {
                throw LocalFailure("Text recognition results differ. Your local files are intact.")
            }
            try store.acknowledge(item, "ocr")
        }
        if let title = store.confirmedTitle(item), !store.acknowledged(item, "title") {
            let data = try await put(capture + "/confirm", json: JSONEncoder().encode(["title": title]))
            struct Echo: Decodable { let id:String? }
            guard let card = try JSONDecoder().decode(Echo.self, from: data).id, UUID(uuidString: card) != nil else {
                throw LocalFailure("Confirmation details differ. Your local files are intact.")
            }
            try store.acknowledge(item, "title")
        }
        for op in try store.clueOperations(item) where !store.acknowledged(item,op.operationId) {
            func alreadyApplied() async throws -> Bool {
                try await inspectOperation(op.operationId, entity: item.id, kind: "captures", version: op.baseVersion+1,
                                           manifestHash: nil, connection: connection) == .landed
            }
            if try await alreadyApplied() {
                try store.acknowledge(item, op.operationId)
                continue
            }
            do {
                let data = try await put("api/items/captures/"+item.id+"/operations",json:JSONEncoder().encode(op),method:"POST")
                struct Echo: Decodable { let id:String?; let operationId:String? }
                let echo = try JSONDecoder().decode(Echo.self, from: data)
                guard echo.id == item.id, echo.operationId == op.operationId else {
                    throw LocalFailure("The operation receipt differs. Your local files are intact.")
                }
            } catch let issue as SyncHTTP { throw issue } catch {
                if try await !alreadyApplied() { throw error }
            }
            try store.acknowledge(item,op.operationId)
        }
    }
}

@MainActor
final class AutoSync {
    let engine: SyncEngine
    private let store: LocalStore
    private let connection: () -> Connection
    private let didFinish: (String?) -> Void
    private let monitor = NWPathMonitor()
    private var timer: Timer?
    private var inFlight: Task<Void, Never>?

    init(store: LocalStore, engine: SyncEngine = SyncEngine(), connection: @escaping () -> Connection = { .current },
         didFinish: @escaping (String?) -> Void = { _ in }) {
        self.store = store
        self.engine = engine
        self.connection = connection
        self.didFinish = didFinish
    }

    private var failures=0
    private var busy=false
    private var again=false
    private var online=true
    private var stopped=false
    private var unit:TimeInterval=2

    func start(interval:TimeInterval=2) {
        unit=interval
        monitor.pathUpdateHandler={ [weak self] path in
            Task { @MainActor in
                guard let self else{return}
                let connected = path.status == .satisfied
                guard self.online != connected else { return }
                self.online = connected
                if connected { self.failures = 0; self.kick() } else { self.timer?.invalidate() }
            }
        }
        monitor.start(queue:DispatchQueue(label:"jianxiang.reachability"))
        kick()
    }
    func stop() {stopped=true;timer?.invalidate();inFlight?.cancel();monitor.cancel()}
    func kick() {
        guard online,!stopped else{return}
        if busy {again=true;return}
        timer?.invalidate()
        busy=true
        inFlight = Task { [self] in
            let problem=await engine.flush(store,connection:connection())
            busy=false
            guard !stopped else{return}
            didFinish(problem)
            if again && problem==nil {again=false;kick();return}
            again=false
            if problem==nil {failures=0;return}
            if await engine.needsPairing {return}
            failures+=1
            let interval=failures>=5 ? 300 : min(60,unit*pow(2,Double(failures-1)))*Double.random(in:0.9...1.1)
            let wait=max(interval,await engine.minimumDelay)
            timer=Timer.scheduledTimer(withTimeInterval:wait,repeats:false){ [weak self] _ in Task {@MainActor in self?.kick()} }
        }
    }
    deinit {timer?.invalidate();inFlight?.cancel();monitor.cancel()}
}
