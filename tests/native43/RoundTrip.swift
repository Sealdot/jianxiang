import AppKit

// Run only against the disposable loopback service created by roundtrip.py.
// The fetch phase calls the same library functions used by the iOS remote view.
@main enum RoundTrip {
    @MainActor static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let env=ProcessInfo.processInfo.environment
        let mode=CommandLine.arguments[1]
        guard let base=env["JX_ACCEPT_CONTAINER"], let text=env["TEST_TEXT"],
              env["JX_ACCEPT_URL"]?.hasPrefix("http://127.0.0.1:") == true,
              let identity=Connection.current.identity, identity.profile == "test" else {
            throw LocalFailure("Missing isolated fixture")
        }
        let store=try LocalStore.boundStore(for:identity,in:URL(fileURLWithPath:base))
        let connection=Connection.current
        if mode == "offline" {
            var saved=[LocalRecord]()
            let view=try QuickCaptureView(store:store,saved:{ saved.append($0) },cancelled:{})
            view.input.string=text
            view.commit()
            guard saved.count == 1, store.pending(saved[0]),
                  try store.itemManifest(saved[0]).first?.text == text else { throw LocalFailure("Offline capture failed") }
            let failure=await SyncEngine().flush(store,connection:connection)
            guard failure != nil, store.pending(saved[0]) else { throw LocalFailure("Offline queue was lost") }
            print(saved[0].id)
        } else if mode == "sync" {
            let row=try store.records().first!
            guard row.id == env["TEST_ID"], store.pending(row) else { throw LocalFailure("Missing queued capture") }
            if let error=await SyncEngine().flush(store,connection:connection) { throw LocalFailure(error) }
            guard !store.pending(row) else { throw LocalFailure("Missing acknowledgement") }
        } else {
            let results=try await NativeLibrary.lookup("Tidal lantern",connection:connection)
            guard results.count == 1, let match=results.first, match.id == env["TEST_ID"] else {
                throw LocalFailure("Unexpected remote search result")
            }
            let item=try await NativeLibrary.fetch(match.id,connection:connection,store:store,match:match)
            let parts=try store.itemManifest(item)
            guard item.id == match.id, parts.count == 1, parts[0].text == text,
                  !store.pending(item) else { throw LocalFailure("Original or ID changed") }
        }
    }
}
