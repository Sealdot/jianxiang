import AppKit
import Carbon

// Configure or disable the global capture shortcut in UserDefaults.
// "hotkeyDisabled" Bool   The menu bar and pairing remain available.
// "hotkeyKey"      String Name from HotKeySpec.keys, default "space".
//   "hotkeyControl"/"hotkeyOption"/"hotkeyShift"/"hotkeyCommand" Bool
// "shortcutShift"  Bool   Fallback for profiles predating hotkeyShift.
// HotKeySpec.resolve(defaults).displayName provides the current shortcut label.
struct HotKeySpec: Equatable {
    var disabled = false
    var keyName = "space"
    var keyCode: UInt32 = UInt32(kVK_Space)
    var control = true
    var option = true
    var shift = false
    var command = false

    var modifiers: UInt32 {
        UInt32((control ? controlKey : 0) | (option ? optionKey : 0)
               | (shift ? shiftKey : 0) | (command ? cmdKey : 0))
    }
    var displayName: String {
        if disabled { return jxText("Off") }
        return (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "")
            + (command ? "⌘" : "") + (Self.names[keyName] ?? keyName.uppercased())
    }
    static let keys: [(name: String, code: UInt32, label: String)] = [
        ("space", UInt32(kVK_Space), jxText("Space")), ("comma", UInt32(kVK_ANSI_Comma), ","),
        ("period", UInt32(kVK_ANSI_Period), "."), ("n", UInt32(kVK_ANSI_N), "N"),
        ("v", UInt32(kVK_ANSI_V), "V"), ("b", UInt32(kVK_ANSI_B), "B"),
        ("j", UInt32(kVK_ANSI_J), "J"), ("k", UInt32(kVK_ANSI_K), "K"),
        ("f5", UInt32(kVK_F5), "F5"), ("f6", UInt32(kVK_F6), "F6"),
        ("f8", UInt32(kVK_F8), "F8"), ("f9", UInt32(kVK_F9), "F9"),
    ]
    static let names = Dictionary(uniqueKeysWithValues: keys.map { ($0.name, $0.label) })

    static func resolve(_ defaults: UserDefaults) -> HotKeySpec {
        var spec = HotKeySpec()
        spec.disabled = defaults.bool(forKey: "hotkeyDisabled")
        if let name = defaults.string(forKey: "hotkeyKey"),
           let key = keys.first(where: { $0.name == name.lowercased() }) {
            spec.keyName = key.name
            spec.keyCode = key.code
        }
        spec.shift = defaults.object(forKey: "hotkeyShift") != nil
            ? defaults.bool(forKey: "hotkeyShift") : defaults.bool(forKey: "shortcutShift")
        if defaults.object(forKey: "hotkeyControl") != nil { spec.control = defaults.bool(forKey: "hotkeyControl") }
        if defaults.object(forKey: "hotkeyOption") != nil { spec.option = defaults.bool(forKey: "hotkeyOption") }
        spec.command = defaults.bool(forKey: "hotkeyCommand")
        return spec
    }
    static func persist(_ spec: HotKeySpec, to defaults: UserDefaults) {
        defaults.set(spec.disabled, forKey: "hotkeyDisabled")
        defaults.set(spec.keyName, forKey: "hotkeyKey")
        defaults.set(spec.control, forKey: "hotkeyControl")
        defaults.set(spec.option, forKey: "hotkeyOption")
        defaults.set(spec.shift, forKey: "hotkeyShift")
        defaults.set(spec.command, forKey: "hotkeyCommand")
    }
}

final class HotKey {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void
    let spec: HotKeySpec

    init(spec: HotKeySpec, action: @escaping () -> Void) throws {
        self.action = action
        self.spec = spec
        try register()
    }
    convenience init(useShift: Bool = false, action: @escaping () -> Void) throws {
        var spec = HotKeySpec()
        spec.shift = useShift
        try self.init(spec: spec, action: action)
    }
    convenience init(defaults: UserDefaults = .standard, action: @escaping () -> Void) throws {
        try self.init(spec: HotKeySpec.resolve(defaults), action: action)
    }

    private func register() throws {
        guard !spec.disabled else { return }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, _, pointer in
            guard let pointer else { return OSStatus(eventNotHandledErr) }
            Unmanaged<HotKey>.fromOpaque(pointer).takeUnretainedValue().action()
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installed == noErr else { throw LocalFailure(jxText("Could not listen for keyboard shortcuts.")) }
        let id = EventHotKeyID(signature: 0x4A584854, id: 1)
        let status = RegisterEventHotKey(spec.keyCode, spec.modifiers, id, GetApplicationEventTarget(), 0, &hotKey)
        guard status == noErr else {
            if let handler { RemoveEventHandler(handler); self.handler = nil }
            throw status == OSStatus(eventHotKeyExistsErr)
                ? LocalFailure(jxText("%1$@ is already in use. Choose another shortcut or use the menu bar.", spec.displayName))
                : LocalFailure(jxText("Could not register %1$@ (status %2$@).", spec.displayName, status))
        }
    }

    deinit {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }
}
