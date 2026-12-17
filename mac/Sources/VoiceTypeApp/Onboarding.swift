import AppKit
import SwiftUI
import VoiceTypeCore

final class OnboardingModel: ObservableObject {
    @Published var tryText = ""
    @Published var importReport = ""
    @Published var refresh = 0
    private var timer: Timer?
    private struct Snapshot: Equatable {
        let permissions: SetupStatus
        let key: TriggerKey?
        let fn: Bool?
        let paused: Bool
    }

    // A retained hosting controller can outlive its closed window. Stop explicitly on close, too.
    func start(_ app: AppDelegate) {
        guard timer == nil else { return }
        var previous: Snapshot?
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self, weak app] _ in
            guard let self, let app else { return }
            app.refreshTrigger()
            let state = Snapshot(permissions: app.setupStatus, key: app.activeKey,
                                 fn: TriggerKey.current == .fn ? FnKeySetting.isDoNothing : nil, paused: app.isPaused)
            if state != previous { previous = state; self.refresh += 1 }
        }
        timer?.tolerance = 0.15
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }
}

/// Setup and Settings use the same permission actions, including the native first microphone prompt.
struct PermissionRow: View {
    let kind: Permissions.Kind
    let granted: Bool
    let refresh: () -> Void

    private var title: String {
        switch kind {
        case .microphone: return "Microphone"
        case .accessibility: return "Auto-paste in other apps"
        case .inputMonitoring: return "Dictation key · \(TriggerKey.current.short)"
        }
    }

    private var detail: String {
        switch kind {
        case .microphone: return "Required for dictation. Audio stays on this Mac."
        case .accessibility: return granted ? "Accessibility is on." : "Without Accessibility, VoiceType copies the text. Press ⌘V to paste."
        case .inputMonitoring: return "Input Monitoring lets VoiceType detect the key. It never records what you type."
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(granted ? Color.green : .secondary).font(.title3)
                .accessibilityLabel(granted ? "Allowed" : "Not allowed")
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if !granted {
                let title = kind == .microphone && !Permissions.hasAsked(kind) ? "Allow microphone" : Permissions.buttonTitle(kind)
                Button(title) { Permissions.request(kind, then: refresh) }
                    .fixedSize()
            }
        }
    }
}

struct KeyboardSettingRow: View {
    let doNothing: Bool?
    var body: some View {
        HStack {
            Label(doNothing == true ? "fn is set to Do Nothing" : "Set “Press fn key to” to Do Nothing",
                  systemImage: doNothing == true ? "checkmark.circle.fill" : "keyboard")
                .foregroundStyle(doNothing == true ? Color.green : doNothing == false ? Color.orange : .secondary)
            Spacer()
            if doNothing != true { Button("Keyboard Settings…") { FnKeySetting.openKeyboardSettings() } }
        }
        .font(.caption).controlSize(.small)
    }
}

struct OnboardingView: View {
    let app: AppDelegate
    @ObservedObject var model: OnboardingModel
    @AppStorage(Key.language) private var language = "en"
    @AppStorage(Key.script) private var script = "latin"
    @AppStorage(Key.trigger) private var trigger = TriggerKey.fn.rawValue

    var body: some View {
        let _ = model.refresh
        let status = app.setupStatus
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    if ModelRoots.temporaryLocation(Bundle.main.bundlePath) {
                        Label("Drag VoiceType to Applications (or ~/Applications without admin rights), then open it there so macOS remembers your permissions.", systemImage: "externaldrive.badge.exclamationmark")
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12).background(Color.orange.opacity(0.13), in: RoundedRectangle(cornerRadius: 10))
                    }
                    Label("Dictate on this Mac", systemImage: "waveform")
                        .font(.title2.bold()).foregroundStyle(.primary)
                    if !status.modelReady { speechModel }
                    languageStrip
                    PermissionRow(kind: .microphone, granted: status.microphone, refresh: refresh)
                    tryBox(status)
                    Text("Optional").font(.headline).foregroundStyle(.secondary)
                    PermissionRow(kind: .accessibility, granted: status.accessibility, refresh: refresh)
                    if trigger != TriggerKey.optionSpace.rawValue {
                        PermissionRow(kind: .inputMonitoring, granted: status.inputMonitoring, refresh: refresh)
                        if trigger == TriggerKey.fn.rawValue { KeyboardSettingRow(doNothing: FnKeySetting.isDoNothing) }
                    }
                }
                .padding(.horizontal, 26).padding(.vertical, 20)
            }
            Divider()
            HStack {
                Label("Works offline", systemImage: "lock.fill").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { app.finishOnboarding() }.keyboardShortcut(.defaultAction)
                    .disabled(status.blocker != nil)
            }
            .padding(.horizontal, 26).padding(.vertical, 14)
        }
        .frame(width: 610, height: 560)
        .onAppear { model.start(app) }
        .onDisappear { model.stop() }
        .onChange(of: trigger) { app.applyTrigger(); model.refresh += 1 }
        .onChange(of: language) { app.dictation.warmUp() }
    }

    private func refresh() {
        app.refreshTrigger()
        model.refresh += 1
    }

    private var speechModel: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Speech model").fontWeight(.medium)
                Spacer()
                Button("Download (\(KnownModels.recommended.sizeText))") { app.downloadModel() }
                Button("Import…") { app.importModels { model.importReport = $0; refresh() } }
            }
            Text(model.importReport.isEmpty ? "Download in your browser, then import \(KnownModels.recommended.fileName)." : model.importReport)
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private var languageStrip: some View {
        HStack(spacing: 12) {
            Text("Language").fontWeight(.medium)
            Picker("Language", selection: $language) {
                Text("English").tag("en")
                Text("हिंदी").tag("hi")
                Text("Both").tag("auto")
            }
            if language != "en" {
                Picker("Write Hindi in", selection: $script) {
                    Text("Latin").tag("latin")
                    Text("Devanagari").tag("devanagari")
                }
            }
        }
        .pickerStyle(.segmented).labelsHidden()
    }

    private func tryBox(_ status: SetupStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Try it").font(.headline)
                Spacer()
                Picker("Dictation key", selection: $trigger) {
                    ForEach(TriggerKey.allCases, id: \.rawValue) { Text($0.short).tag($0.rawValue) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 256).disabled(app.dictation.isRecording)
            }
            if app.isPaused {
                Button("Resume dictation") { app.togglePause(); refresh() }
            } else if app.hotkeyConflict {
                HStack {
                    Text(app.conflictHint).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    Button(app.dictation.isRecording ? "Finish" : "Start hands-free") { app.menuDictation() }
                        .disabled(status.blocker != nil)
                }
            } else if let key = app.activeKey {
                Text(status.blocker ?? (key == TriggerKey.current ? "Hold \(key.short) to speak and test. Release to see your words."
                    : "Hold \(key.short) to test now. \(app.keyHint ?? "")"))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            TextEditor(text: $model.tryText).font(.body).frame(height: 65)
                .disabled(status.blocker != nil)
                .accessibilityLabel("Try dictation")
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.12)))
        }
        .padding(14).background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
    }
}
