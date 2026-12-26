import AppIntents
import Foundation
import SwiftUI

/// Shortcuts resolves its Clipboard variable in the system process. The app
/// receives only the supplied value, never polls UIPasteboard in the background.
struct SaveContentIntent: AppIntent {
    static var title: LocalizedStringResource = "Save Content"
    static var description = IntentDescription("Save text or a link to Jianxiang. Use the Clipboard variable to capture from Control Center.")
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresAuthentication }
    static var openAppWhenRun: Bool { false }

    @Parameter(title: "Content", description: "Choose Clipboard or provide text or a URL.",
               inputConnectionBehavior: .connectToPreviousIntentResult)
    var content: String?

    @Parameter(title: "Allow Duplicates", default: false)
    var allowDuplicate: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Save \(\.$content)") { \.$allowDuplicate }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LocalFailure("Copy text or a link and set Content to Clipboard.")
        }
        guard content.utf8.count <= 200_000 else { throw LocalFailure("Too long. Save this in smaller sections.") }
        let result: QuickCapture.Receipt
        do {
            result = try LocalStore.withCaptureStore { store in
                try QuickCapture.shortcut(content, store: store, allowDuplicate: allowDuplicate)
            }
        } catch {
            throw LocalFailure("Open Jianxiang to check the library and available storage before trying again.")
        }
        await MainActor.run {
            NotificationCenter.default.post(name: QuickCapture.changed, object: nil)
        }
        if result.duplicate { return .result(dialog: "Already saved. Skipped a duplicate.") }
        return .result(dialog: "Saved to Jianxiang")
    }
}

#if os(iOS)
struct ShortcutHelp: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("Save copied text or a link without disturbing your draft. Shortcut captures are excluded from automatic GPT analysis.", systemImage:"bolt.circle.fill")
                }
                Section("Set up in Shortcuts") {
                    Text("1. Tap + in Shortcuts and create a shortcut called Save Clipboard.")
                    Text("2. Search for Jianxiang and add the action Save Content.")
                    Text("3. Set Content to the Clipboard variable, or use Get Clipboard before the action.")
                    Text("4. Save, copy a short sample and run once to approve access.")
                }
                Section("Control Center") {
                    if #available(iOS 18, *) {
                        Text("Touch and hold an empty area in Control Center. Add a Shortcut control and choose Save Clipboard.")
                    } else {
                        Text("Custom controls require iOS 18. Use Shortcuts or add the shortcut to your Home Screen.")
                    }
                }
                Section("Privacy") {
                    Text("Only run it on content you intend to save. Avoid passwords and verification codes.")
                    Text("Identical captures within 30 seconds are skipped unless you enable Allow Duplicates.")
                }
            }
            .navigationTitle("Shortcuts").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
#endif
