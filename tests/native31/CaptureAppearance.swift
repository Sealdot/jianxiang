import AppKit

enum CaptureAppearance {
    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        for lang in ["en","zh-Hans"] {
            MacStrings.language = lang
            try verify(prefix:lang == "en" ? "" : "zh-")
        }
        MacStrings.language = "en"
    }
    @MainActor private static func verify(prefix:String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LocalStore(root: root)
        var didSave = false
        let panel = InputPanel()
        let view = try QuickCaptureView(store: store, saved: { _ in didSave = true }, cancelled: {})
        let light = NSAppearance(named: .aqua)!
        let dark = NSAppearance(named: .darkAqua)!
        // A panel can be installed while the caller is drawing in a different appearance.
        panel.appearance = dark
        light.performAsCurrentDrawingAppearance { panel.install(view) }
        let save = view.subviews.compactMap { $0 as? ReaderAction }.first!
        var failures = [String]()

        func check(_ name: String, _ appearance: NSAppearance, enabled: Bool, height: CGFloat = 138) throws {
            panel.appearance = appearance
            view.resume()
            view.layoutSubtreeIfNeeded()
            precondition(!panel.isVisible && !NSApp.isActive)
            precondition(view.bounds.height == height && save.isEnabled == enabled)
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: bitmap)
            if let folder = ProcessInfo.processInfo.environment["CAPTURE_SNAPSHOTS"] {
                let url = URL(fileURLWithPath: folder).appendingPathComponent(prefix + name + ".png")
                try bitmap.representation(using: .png, properties: [:])!.write(to: url)
            }
            func brightness(_ x: Int, _ y: Int) -> CGFloat {
                let pixel = bitmap.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
                precondition(pixel.alphaComponent > 0.95)
                return pixel.brightnessComponent
            }
            let scale = bitmap.pixelsWide / 560
            let editor = brightness(270 * scale, 60 * scale)
            let toolbar = brightness(470 * scale, bitmap.pixelsHigh - 34 * scale)
            if abs(toolbar - editor) > 0.08 || (appearance === dark ? toolbar > 0.4 : toolbar < 0.7) {
                failures.append(name + " mismatched background")
            }
            // Check actual ink in the attachment, home, shortcut and save regions.
            for (left, right) in [(12,104), (112,252), (300,472), (482,552)] {
                var contrast: CGFloat = 0
                for x in (left * scale)..<(right * scale) {
                    for y in (10 * scale)..<(25 * scale) {
                        contrast = max(contrast, abs(brightness(x, bitmap.pixelsHigh - y) - toolbar))
                    }
                }
                if contrast < 0.22 { failures.append(name + " invisible control at x=\(left)") }
            }
            print(name, "editor", editor, "toolbar", toolbar, "save", save.isEnabled)
        }

        try check("dark", dark, enabled: false)
        try check("light", light, enabled: false)
        try check("dark-again", dark, enabled: false)
        view.input.insertText("下次散步时，带上相机。", replacementRange: NSRange(location: 0, length: 0))
        try check("typed", dark, enabled: true)
        view.attachLink(URL(string: "https://example.invalid/notes")!)
        try check("attachment", dark, enabled: true, height: 184)
        try check("attachment-light", light, enabled: true, height: 184)
        view.remove(at: 0)
        try check("restored", dark, enabled: true)
        view.commit()
        precondition(didSave)
        guard failures.isEmpty else { print(failures); exit(1) }
        print("CAPTURE_APPEARANCE_OK")
    }
}
