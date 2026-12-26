import SwiftUI

struct AISettings: View {
    @EnvironmentObject var mind: ThinkingSession
    @Environment(\.dismiss) private var dismiss
    @AppStorage("focusCaptureOnLaunch") private var focusOnLaunch = true
    @State private var key = ""
    @State private var model = ""
    @State private var profile=ModelService.openAI.profile
    @State private var links=false
    @State private var extracted=false
    @State private var approveSources=false
    @State private var saved=false
    @State private var discardKey=false
    @State private var showProviders=false
    private var invalidModel:Bool { (try? PersonalGPT.validate(model:model.trimmingCharacters(in:.whitespacesAndNewlines))) == nil }
    private var busy:Bool { working || mind.runningBatch || mind.readingSources }
    private var sourceChanged:Bool { links != (mind.state.autoReadLinks==true) || extracted != (mind.state.analyzeSources==true) }
    @State private var automatic = false
    @State private var meaning = true
    @State private var launch = true
    @State private var confirm = false
    @State private var remove = false
    @State private var loaded = false
    @State private var testing: Probe?
    @State private var request: Task<Void,Never>?
    @State private var message = ""
    @State private var problem = false
    private enum Field { case key, model }
    @FocusState private var editing: Field?
    private enum Probe { case network, model }
    private var working: Bool { testing != nil }
    private var replacing: Bool { !key.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }
    private var testAndSave:Bool { !saved && replacing && !invalidModel }
    private var keyReady: Bool { saved || replacing }
    private var apiChanged: Bool { replacing || model != mind.state.model || profile != mind.state.profile }
    private var changed: Bool {
        loaded && (sourceChanged || apiChanged || (keyReady && meaning != mind.state.wantsMeaning) || automatic != mind.state.automatic || launch != focusOnLaunch)
    }

    private func report(_ error: Error) {
        message = error.localizedDescription
        problem = true
    }

    private func save() {
        editing = nil
        do {
            if apiChanged { try mind.configure(profile,key:key,model:model) }
            guard mind.update({ data in
                data.autoReadLinks=links
                data.analyzeSources=automatic && extracted && keyReady
            }) else { throw ThinkingError("Could not save reading preferences.") }
            if keyReady && meaning != mind.state.wantsMeaning { try mind.setMeaning(meaning) }
            if automatic != mind.state.automatic {
                mind.automatic(automatic)
                guard mind.state.automatic == automatic else {
                    throw ThinkingError("Could not save automatic analysis. Check the key and free space.")
                }
            }
            focusOnLaunch = launch
            key = ""
            dismiss()
        } catch { report(error) }
    }

    private func test(_ probe: Probe) {
        editing = nil
        message = ""
        testing = probe
        request = Task {
            defer { testing = nil; request = nil }
            do {
                if probe == .network {
                    try await mind.checkNetwork(profile:profile)
                    message = profile.label + " responded. No key or notes sent. Test the model separately."
                } else {
                    let commit=testAndSave
                    try await mind.testConnection(key:key,model:model,checkMeaning:meaning,profile:profile)
                    try Task.checkCancellation()
                    if commit { save();return }
                    message = (meaning ? "Text and AI connections passed." : "Text model passed.") + (changed ? " Tap Save to keep these settings." : "")
                }
                problem = false
            } catch {
                if Task.isCancelled { message = "Test canceled."; problem = false }
                else {
                    if error.localizedDescription.contains("AI connections failed") {
                        meaning=false
                        report(ThinkingError("Text model passed. AI connections switched off for this setup. " + error.localizedDescription))
                    } else { report(error) }
                }
            }
        }
    }

    private var credentials: some View {
        Section {
            Picker("Provider",selection:Binding(get:{ profile.service },set:{ value in
                guard value != profile.service else { return }
                key=""; message=""; automatic=false;extracted=false
                profile = value == mind.state.profile.service ? mind.state.profile : value.profile
                saved=mind.hasKey(profile)
                model = value == mind.state.profile.service ? mind.state.model : value.model
                meaning = saved && value == mind.state.profile.service && mind.state.wantsMeaning && !profile.embedding.isEmpty
            })) { ForEach(ModelService.allCases,id:\.self) { Text($0.rawValue).tag($0) } }
            .accessibilityIdentifier("service-provider")
            if profile.service == .custom {
                TextField("https://your-provider.example/v1",text:Binding(get:{profile.customBase},set:{ url in
                    key="";automatic=false;extracted=false;profile.customBase=url;saved=mind.hasKey(profile)
                })).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                Text("Use only a trusted endpoint. This address receives your key and approved content.").font(.footnote)
            } else { Text(profile.base).font(.caption).foregroundStyle(.secondary) }
            Label(replacing ? "Unsaved key" : saved ? "Key saved for this library" : "No key saved",
                  systemImage:replacing ? "pencil" : saved ? "lock.fill" : "key")
            SecureField(saved ? "Replace API key" : "API key",text:$key)
                .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                .accessibilityIdentifier("openai-key").focused($editing,equals:.key)
            LabeledContent("Model") {
                TextField("Model ID",text:$model).textInputAutocapitalization(.never)
                    .autocorrectionDisabled().multilineTextAlignment(.trailing)
                    .accessibilityIdentifier("openai-model").focused($editing,equals:.model)
            }
            if invalidModel {
                Text(profile.service == .doubao ? "Enter a model or endpoint ID from Ark." : "Enter the complete model ID.").font(.footnote).foregroundStyle(JournalStyle.accent)
                if !profile.service.model.isEmpty { Button("Use " + profile.service.model) { model=profile.service.model } }
            }
            if profile.service != .deepSeek {
                DisclosureGroup("Vision & embeddings") {
                    LabeledContent("Vision") {
                        TextField("Optional ID",text:$profile.vision).multilineTextAlignment(.trailing)
                    }
                    if profile.service != .doubao {
                        LabeledContent("Embedding") {
                            TextField("Optional ID",text:$profile.embedding).multilineTextAlignment(.trailing)
                        }
                        Text("Requires 256-dimension OpenAI-compatible embeddings. Leave blank for keyword matching.").font(.footnote)
                    }
                }.textInputAutocapitalization(.never).autocorrectionDisabled()
            }
        } header: { Text("AI service") } footer: {
            Text("Use a restricted project key on your own device. Save keeps it in this iPhone’s Keychain for the current library.")
        }.disabled(busy)
    }

    private var tests: some View {
        Section {
            if let testing {
                HStack {
                    ProgressView()
                    Text(testing == .network ? "Checking network…" : "Testing key and model…")
                    Spacer()
                    Button("Cancel") { request?.cancel() }.buttonStyle(.borderless)
                }
            } else {
                Button("Check network",systemImage:"network") { test(.network) }
                    .accessibilityIdentifier("openai-network")
                Button(testAndSave ? "Test & save" : "Test key & model",systemImage:"sparkles") { test(.model) }
                    .disabled(!keyReady || invalidModel || mind.runningBatch).accessibilityIdentifier("openai-test")
            }
            if !keyReady || invalidModel {
                Text("Enter a key and model ID to test.").font(.footnote).foregroundStyle(.secondary)
            }
            if !message.isEmpty {
                Label(message,systemImage:problem ? "exclamationmark.triangle" : "info.circle")
                    .foregroundStyle(problem ? JournalStyle.accent : .secondary)
                    .font(.callout).textSelection(.enabled).accessibilityIdentifier("openai-status")
                if problem && message.contains("URL ") {
                    Button("Check other providers") { showProviders=true }
                }
                if problem && replacing && message.contains("URL ") {
                    Text("Your key isn’t saved yet. Tap Save to keep it on this iPhone, then test again when you’re online.")
                        .font(.footnote).accessibilityIdentifier("openai-offline-save")
                }
            }
        } header: { Text("Diagnostics") } footer: {
            Text("Check network sends no key. Testing sends a fictional note to the text model" + (meaning && keyReady ? " and " + profile.embedding : "") + ". Vision is tested only on request in Read sources. API charges may apply." + (testAndSave ? " A successful test saves your settings." : " Tests don’t save changes."))
        }
    }

    @ViewBuilder private var preferences: some View {
        Section {
            Toggle("AI connections",isOn:Binding(get:{ keyReady && meaning },set:{ meaning = $0 }))
                .disabled(!keyReady || profile.embedding.isEmpty || busy).accessibilityIdentifier("semantic-toggle")
            if keyReady && meaning {
                Label(mind.index.meanings.count == 1 ? "1 note indexed on this iPhone" : "\(mind.index.meanings.count) notes indexed on this iPhone",systemImage:"point.3.connected.trianglepath.dotted")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        } header: { Text("Related notes") } footer: {
            if keyReady && meaning {
                Text("Find similar ideas even when the words differ. Each approved analysis sends the same text to \(profile.label) for embeddings. API charges apply. Use Library → Analyze notes to include older notes.")
            } else {
                Text("Matching words on this iPhone. AI connections require an embedding model and a saved key.")
            }
        }
        Section {
            Toggle("Read new links",isOn:$links)
            Text("After undo, open new Focus links and public captions directly with the site. Sites see a visit. Images and PDFs are read on this device.").font(.footnote).foregroundStyle(.secondary)
            Toggle("Auto-analyze new notes",isOn:Binding(get:{ automatic },set:{ enabled in
                if enabled { confirm = true } else { automatic = false;extracted=false }
            })).disabled(!keyReady || working).accessibilityIdentifier("openai-auto")
            if automatic {
                Toggle("Include extracted text",isOn:Binding(get:{extracted},set:{ enabled in
                    if enabled { approveSources=true } else { extracted=false }
                }))
            }
        } header: { Text("New Focus notes") } footer: {
            Text("After the undo period, send up to 12,000 characters and capture time for each new Focus note. Text may contain links. Extracted text needs separate approval. No original files, shortcuts or Ask chats are sent. Use Analyze notes in Library for older notes. Saving with this off clears pending automatic requests.")
        }
        Section("Capture") {
            Toggle("Show keyboard on launch",isOn:$launch).disabled(working).accessibilityIdentifier("capture-autofocus")
        }
        if saved && profile.scope==mind.state.profile.scope {
            Section {
                Button("Remove API key",role:.destructive) { remove = true }
                    .disabled(working || changed || mind.runningBatch)
            } footer: { Text("Your notes, conversations and saved insights stay on this device.") }
        }
    }
    var body: some View {
        NavigationStack {
            Form {
                if mind.runningBatch || mind.readingSources { Text("Pause bulk analysis to change the key or model.").font(.footnote) }
                credentials
                tests
                preferences.disabled(busy)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button(changed ? "Cancel" : "Close") { request?.cancel(); if replacing { discardKey=true } else { dismiss() } }
                        .accessibilityIdentifier("settings-close")
                }
                if changed {
                    ToolbarItem(placement:.confirmationAction) {
                        Button("Save") { save() }.disabled(busy || !mind.canWrite || (apiChanged && invalidModel)).accessibilityIdentifier("openai-save")
                    }
                }
            }
            .interactiveDismissDisabled(changed || working)
            .onAppear {
                guard !loaded else { return }
                profile=mind.state.profile; saved=mind.configured
                links=mind.state.autoReadLinks==true;extracted=mind.state.analyzeSources==true && mind.state.automatic
                model = mind.state.model; meaning = saved && mind.state.wantsMeaning; automatic = mind.state.automatic; launch = focusOnLaunch; loaded = true
            }
            .onChange(of:key) { _,_ in message = "" }
            .onChange(of:profile) { _,_ in message=""; if profile.embedding.isEmpty { meaning=false } }
            .onChange(of:model) { _,_ in message = "" }
            .onChange(of:meaning) { _,_ in message = "" }
            .onDisappear { request?.cancel(); key = "" }
            .confirmationDialog("Discard unsaved key?",isPresented:$discardKey,titleVisibility:.visible) {
                Button("Discard changes",role:.destructive) { key="";dismiss() }
                Button("Keep editing",role:.cancel) {}
            }
            .alert("Try another provider",isPresented:$showProviders) {
                Button("OK",role:.cancel) {}
            } message: { Text("Choose Provider at the top. Each service needs its own key. Check network tests the selected address without sending your key or notes.") }
            .confirmationDialog("Include extracted text?",isPresented:$approveSources,titleVisibility:.visible) {
                Button("Include when I save") { extracted=true }
                Button("Cancel",role:.cancel) {}
            } message: { Text("New Focus notes can send article, transcript, image and PDF text to \(profile.label) for analysis and any enabled embeddings. API charges apply. Images themselves are never uploaded automatically.") }
            .confirmationDialog("Send new Focus notes to \(profile.label)?",isPresented:$confirm,titleVisibility:.visible) {
                Button("Enable when I save") { automatic = true }
                Button("Cancel",role:.cancel) {}
            } message: { Text(meaning ? "After undo expires, new Focus text and capture time go to \(profile.label) for analysis. The same text goes once more for AI connections. API charges may apply." : "New typed or pasted text and capture times will be sent after the undo period. API charges may apply.") }
            .confirmationDialog("Remove this library’s key?",isPresented:$remove,titleVisibility:.visible) {
                Button("Remove key",role:.destructive) {
                    do { try mind.forget(); key = ""; automatic = false; extracted=false; saved=false; meaning = mind.state.wantsMeaning; message = "Key removed."; problem = false }
                    catch { report(error) }
                }
                Button("Cancel",role:.cancel) {}
            } message: { Text("This stops automatic analysis. Existing notes and answers are kept.") }
        }
    }
}
