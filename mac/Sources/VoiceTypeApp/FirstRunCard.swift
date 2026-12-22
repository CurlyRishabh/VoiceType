import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VoiceTypeCore

/// What the card shows besides saved settings, and a once-a-second look at what macOS allows: a
/// permission changed in System Settings sends no notification.
final class CardModel: ObservableObject {
    /// Practice words: only on screen, never pasted or saved to History.
    @Published var text = ""
    @Published var importReport = ""
    /// A file is over the drop area. (Not @State: the Command Line Tools have no SwiftUI macro plugin.)
    @Published var dropping = false
    /// The macOS 27.3 steps for auto-paste show instead of the card's state.
    @Published var pasteSteps = false
    @Published var refresh = 0
    private var timer: Timer?
    private var askedMicrophone = false
    private struct Snapshot: Equatable {
        let status: FirstRun
        let key: TriggerKey?
        let monitoring: Bool
        let paste: Bool
        let fn: Bool?
    }
    private var previous: Snapshot?

    // A retained hosting controller can outlive its closed window. Stop explicitly on close, too.
    func start(_ app: AppDelegate) {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self, weak app] _ in
            if let app { self?.look(app) }
        }
        timer?.tolerance = 0.15
        look(app)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func look(_ app: AppDelegate) {
        app.refreshTrigger()
        let paste = Permissions.isGranted(.accessibility)
        let state = Snapshot(status: app.firstRun, key: app.activeKey, monitoring: Permissions.isGranted(.inputMonitoring),
                             paste: paste, fn: TriggerKey.current == .fn ? FnKeySetting.isDoNothing : nil)
        if paste, pasteSteps { pasteSteps = false }
        if state != previous {
            previous = state
            refresh += 1
            Permissions.remember(finishedSetup: state.status.complete) // just allowed: known before the next update
        }
        if state.status.asksMicrophone, !askedMicrophone {
            askedMicrophone = true
            Permissions.request(.microphone) { [weak self, weak app] in
                self?.refresh += 1
                app?.focusCard()
            }
        }
    }
}

/// One permission that is not on yet: what it gives, and the one button that asks for it.
struct PermissionRow: View {
    let kind: Permissions.Kind
    let action: () -> Void

    private var title: String {
        switch kind {
        case .microphone: return "Microphone"
        case .accessibility: return "Paste automatically"
        case .inputMonitoring: return "Use \(TriggerKey.current.short) in every app"
        }
    }

    private var detail: String {
        if Permissions.isLost(kind) {
            // The new list of macOS 27.3 opens with its own steps; the old lists keep a dead entry.
            return kind == .accessibility && Permissions.usesProtectionOverride
                ? "macOS forgot this after an update. Allow it again."
                : "macOS forgot this after an update. Remove VoiceType from the list (−), then allow it again."
        }
        switch kind {
        case .microphone: return "Required for dictation. Audio stays on this Mac."
        case .accessibility: return "Now the text is copied and you press ⌘V."
        case .inputMonitoring: return "macOS asks you to quit and reopen VoiceType once."
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button(Permissions.buttonTitle(kind), action: action).fixedSize()
        }
    }
}

struct KeyboardSettingRow: View {
    var body: some View {
        HStack {
            Label("If fn opens emoji, set “Press fn key to” to Do Nothing.", systemImage: "keyboard")
                .foregroundStyle(.secondary)
            Spacer()
            Button("Keyboard Settings…") { FnKeySetting.openKeyboardSettings() }
        }
        .font(.caption).controlSize(.small)
    }
}

/// The two things VoiceType does better with a permission, each optional. The card offers them
/// after the first words; Settings always.
struct OptionalRows: View {
    let app: AppDelegate
    let refresh: () -> Void

    var body: some View {
        switch FirstRun.keyRow(TriggerKey.current, inputMonitoring: Permissions.isGranted(.inputMonitoring),
                               fnDoesNothing: FnKeySetting.isDoNothing) {
        case .allow: PermissionRow(kind: .inputMonitoring) { Permissions.request(.inputMonitoring, then: refresh) }
        case .keyboardSetting: KeyboardSettingRow()
        case .hidden: EmptyView()
        }
        if !Permissions.isGranted(.accessibility) {
            PermissionRow(kind: .accessibility) { app.askAutoPaste() }
        }
    }
}

struct CardView: View {
    let app: AppDelegate
    @ObservedObject var model: CardModel
    @AppStorage(Key.language) private var language = "en"
    @AppStorage(Key.script) private var script = "latin"
    @AppStorage(Key.trigger) private var trigger = TriggerKey.fn.rawValue

    var body: some View {
        let _ = model.refresh
        VStack(alignment: .leading, spacing: 10) {
            if model.pasteSteps { pasteSteps } else { card(app.firstRun) }
        }
        .padding(.horizontal, 20).padding(.vertical, 16)
        .frame(width: 440, height: 300, alignment: .topLeading)
        .onChange(of: trigger) { app.applyTrigger(); model.refresh += 1 }
        .onChange(of: language) { app.dictation.warmUp() }
    }

    private func refresh() {
        app.refreshTrigger()
        model.refresh += 1
    }

    @ViewBuilder private func card(_ status: FirstRun) -> some View {
        let recording = app.dictation.isRecording
        let key = TriggerKey(rawValue: trigger) ?? .fn
        Text(status.card.title(key: key, listening: recording))
            .font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
        if status.card == .dictate, let problem = key.cardProblem(active: app.activeKey != nil) {
            Text(problem).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        } else if let detail = status.card.detail(heard: !model.text.isEmpty, handsFree: recording && app.dictation.handsFree) {
            Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        switch status.card {
        case .moveToApplications:
            Spacer()
            HStack { Spacer(); Button("Quit") { NSApp.terminate(nil) } }
        case .addModel:
            addModel
        case .microphoneDenied:
            Button("Open Microphone Settings") { Permissions.request(.microphone, then: refresh) }
            Spacer()
        case .microphoneRestricted:
            Spacer()
        case .dictate:
            words
            Button(recording ? "Stop" : "Start dictation") { app.menuDictation() }
                .buttonStyle(.borderedProminent).disabled(status.microphone != .allowed)
            if status.complete {
                OptionalRows(app: app, refresh: refresh)
            } else if key == .fn, FnKeySetting.isDoNothing == false {
                KeyboardSettingRow()
            }
            footer(key, close: status.complete)
        }
    }

    private var words: some View {
        ScrollView {
            Text(model.text.isEmpty ? "Your words appear here." : model.text)
                .foregroundStyle(model.text.isEmpty ? .tertiary : .primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
        .frame(maxHeight: .infinity)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel("Your words")
    }

    private func footer(_ key: TriggerKey, close: Bool) -> some View {
        HStack(spacing: 8) {
            Menu(language == "hi" ? "हिंदी" : language == "auto" ? "English + Hindi" : "English") {
                Picker("Language", selection: $language) {
                    Text("English").tag("en")
                    Text("हिंदी").tag("hi")
                    Text("English + Hindi").tag("auto")
                }
                .pickerStyle(.inline).labelsHidden()
                if language != "en" {
                    Picker("Write Hindi in", selection: $script) {
                        Text("Latin").tag("latin")
                        Text("देवनागरी").tag("devanagari")
                    }
                    .pickerStyle(.inline)
                }
            }
            .fixedSize()
            Menu("Key: \(key.short)") {
                Picker("Dictation key", selection: $trigger) {
                    ForEach(TriggerKey.allCases, id: \.rawValue) { Text($0.short).tag($0.rawValue) }
                }
                .pickerStyle(.inline).labelsHidden()
            }
            .fixedSize().disabled(app.dictation.isRecording)
            Spacer()
            if close { Button("Close") { app.closeCard() } }
        }
        .controlSize(.small)
    }

    /// Lite DMG with no model installed: the browser downloads it (VoiceType has no network access),
    /// then the file is dropped or chosen here. Once it is installed the card moves on by itself.
    private var addModel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button("Download · \(KnownModels.recommended.sizeText)") { app.downloadModel() }
            HStack(spacing: 4) {
                Text("Drop the file here, or")
                Button("choose it.") { app.importModels(report) }.buttonStyle(.link)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 8).strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5]))
                .foregroundStyle(model.dropping ? Color.accentColor : .secondary))
            .onDrop(of: [.fileURL], isTargeted: $model.dropping) { providers in
                guard let file = providers.first else { return false }
                _ = file.loadObject(ofClass: URL.self) { url, _ in
                    if let url { DispatchQueue.main.async { app.importModel(url, report) } }
                }
                return true
            }
            if !model.importReport.isEmpty {
                Text(model.importReport).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private func report(_ text: String) {
        model.importReport = text
        refresh()
    }

    /// macOS 27.3: the switch is several steps deep, so they are listed before the user is sent there.
    @ViewBuilder private var pasteSteps: some View {
        Text("Paste automatically").font(.title2.bold())
        Text("Now the text is copied and you press ⌘V. To paste by itself:").foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: 6) {
            Text("1. Click Open Privacy & Security.")
            Text("2. Open System & App Protection Override.")
            Text("3. Switch on VoiceType and enter your password.")
        }
        Spacer()
        HStack {
            Spacer()
            Button("Not now") { model.pasteSteps = false }
            Button("Open Privacy & Security") { Permissions.openProtectionOverride() }.buttonStyle(.borderedProminent)
        }
    }
}
