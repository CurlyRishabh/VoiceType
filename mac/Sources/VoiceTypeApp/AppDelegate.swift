import AppKit
import AVFoundation
import SwiftUI
import UserNotifications
import VoiceTypeCore

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    let models = ModelStore()
    private let modelChanges = DispatchQueue(label: "VoiceType.modelChanges", qos: .userInitiated)
    let history = HistoryStore()
    let scratchpad = ScratchpadStore()
    let polisher = AppleIntelligencePolisher()
    lazy var speech = SpeechHost(roots: models.roots)
    lazy var dictation = Dictation(models: models, speech: speech, polisher: polisher, history: history)
    let meetingStore = MeetingStore()
    lazy var meetings = MeetingController(models: models, speech: speech, store: meetingStore)
    /// Notices calls starting and ending in other apps (Settings › Meetings › When a call starts).
    let calls = CallDetector()
    private var purgeTimer: Timer?
    /// Watches the field a dictation went into for fixes worth adding to the Dictionary.
    private let corrections = CorrectionWatch()
    /// A call that started while a meeting was still active.
    private var missedCall: CallApps.App?
    /// The call the recording was started for (`meetings.startedForCall`).
    private var recordedCall: CallApps.App?
    /// "Stop recording?" came up for the call that ended last: once is enough.
    private var askedToStop = false
    /// The call card on offer: which call, the seconds it has left (they only run while the card is
    /// on screen and the mouse isn't on it), and whether recording starts when they run out.
    private var callOffer: (app: CallApps.App, left: Double, autoStart: Bool)?
    private var callTimer: Timer?
    let flowBar = FlowBar()

    private let keys = KeyMonitor()
    private var gesture = TriggerGesture()
    private var deadlineTimer: Timer?
    private var elapsedTimer: Timer?
    private var statusItem: NSStatusItem!
    private let mainModel = MainModel()
    private let cardModel = CardModel()
    private var mainWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var cardWindow: NSWindow?
    private var licensesWindow: NSWindow?
    private var lastText: String?
    private var lastApp: String?
    private struct QueuedNotice {
        let notice: MeetingController.Notice
        var requeued = false
    }
    /// Notices waiting for the flow bar while a dictation, call card or earlier notice is showing.
    private var noticeQueue: [QueuedNotice] = []
    /// The queued notice last put on the flow bar (kept so it can be invalidated or yielded once).
    private var shownNotice: QueuedNotice?
    /// Flow bar and windows kept out of screen capture (a meeting is on and the setting allows it).
    private var captureHidden = false

    // MARK: launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        // One VoiceType at a time: two copies (an installed one and a fresh build, say) would both
        // hear the key and paste every dictation twice. The one already running wins.
        if let other = AppIdentity.conflicts(Bundle.main.bundleIdentifier).flatMap(NSRunningApplication.runningApplications(withBundleIdentifier:))
            .first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }) {
            Diagnostics.log("second copy started; already running: \(other.bundleURL?.path ?? "?"); quitting")
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "VoiceType is already running"
            alert.informativeText = "Another copy is open (\(other.bundleURL?.path ?? "unknown location")). Quit it first if you meant to use this one; two copies would type everything twice."
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        AppSettings.registerDefaults()
        DictationMute.restoreLeftovers()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        refreshIcon()

        flowBar.model.onStop = { [weak self] in self?.send(.stopButton) }
        flowBar.model.onMeetingStop = { [weak self] in self?.meetings.stop() }
        flowBar.model.onCancel = { [weak self] in self?.send(.cancelButton) }
        flowBar.model.onOpen = { [weak self] in self?.showMainWindow() }
        flowBar.model.onMeetingOpen = { [weak self] in
            guard let self, let id = self.meetings.currentID else { return }
            self.showMeeting(id)
        }

        keys.onTrigger = { [weak self] down, time in self?.send(down ? .keyDown(time) : .keyUp(time)) }
        keys.onHandsFreeKey = { [weak self] in self?.send(.handsFreeKey) }
        keys.onOtherKey = { [weak self] in self?.send(.otherKey) }
        keys.onEscape = { [weak self] in self?.send(.escape) }
        keys.onMeetingKey = { [weak self] in self?.toggleMeetingRecording() }

        dictation.onState = { [weak self] s in self?.dictationState(s) }
        dictation.onLevel = { [weak self] in self?.flowBar.model.push($0) }
        dictation.onMessage = { [weak self] m in self?.directNotice(m, action: "Fix", onAction: { self?.showCard() }) }
        dictation.onEndedByItself = { [weak self] in self?.gesture.reset(); self?.stopTimers() }
        dictation.onBusy = { [weak self] in
            // Taps while the last dictation is still being typed used to vanish silently.
            self?.directNotice("Still typing the last dictation", seconds: 1.5) {
                self?.dictation.state == .idle ? .idle : .typing
            }
        }
        dictation.onNotice = { [weak self] m in
            self?.directNotice(m, seconds: 4) {
                guard let d = self?.dictation else { return .idle }
                if d.isRecording { return d.handsFree ? .handsFree : .listening }
                return d.state == .idle ? .idle : .typing
            }
        }
        dictation.onResult = { [weak self] r, target in
            guard let self else { return }
            // Words came out, on the card or in another app: nothing is left to set up.
            if FirstRun.completes(r.text) { self.completeFirstRun() }
            // Pin the destination at key-down. Never paste card practice into another app after a focus change.
            if target.onCard {
                if !self.cardModel.text.isEmpty { self.cardModel.text += " " }
                self.cardModel.text += r.text
            } else {
                self.deliver(r.text, appName: target.appName)
            }
        }
        history.onSaveFailed = { [weak self] _ in
            self?.meetingNotice(.init(text: "Couldn’t save History. Is the disk full?", seconds: 8))
        }
        scratchpad.onSaveFailed = { [weak self] in
            self?.meetingNotice(.init(text: "Couldn’t save the Scratchpad. Copy your note somewhere safe", seconds: 10))
        }
        // Only here: a second copy, which quits above, must not touch the files of the one running.
        ProtectedData.whenReadable { [weak self] in self?.history.load(); self?.scratchpad.load() }

        meetings.onPhase = { [weak self] in self?.meetingPhase($0) }
        meetings.onTick = { [weak self] in self?.updateMeetingBar() }
        meetings.onLevel = { [weak self] ch, level in self?.flowBar.model.pushMeeting(ch, level) }
        meetings.onNotice = { [weak self] in self?.meetingNotice($0) }
        meetings.onFinished = { [weak self] in self?.meetingFinished($0) }
        meetings.onRecovered = { [weak self] e in
            self?.meetingNotice(.init(text: "Transcribed an interrupted meeting", action: "Open", run: { self?.showMeeting(e.id) }, seconds: 8))
        }
        meetings.onNeedsSetup = { [weak self] in self?.showSettings() }
        meetings.onRetranscribed = { [weak self] e in
            self?.meetingNotice(.init(text: e.info.status == .failed ? "Re-transcribing failed" : "Transcribed again",
                                      action: "Open", run: { self?.showMeeting(e.id) }, seconds: 8))
        }
        calls.onEvent = { [weak self] in self?.callEvent($0) }
        applyCallDetection()
        // Meeting audio past its keep period goes once an hour (and at launch, with recovery).
        let purge = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in
            guard let self, !self.meetings.isActive else { return }
            self.meetings.purgeExpiredAudio()
        }
        RunLoop.main.add(purge, forMode: .common)
        purgeTimer = purge
        Diagnostics.log("launch: accessibility \(Permissions.isGranted(.accessibility) ? "on" : "OFF"), input monitoring \(Permissions.isGranted(.inputMonitoring) ? "on" : "OFF"), microphone \(Permissions.isGranted(.microphone) ? "on" : "OFF"), trigger \(TriggerKey.current.rawValue)")
        // A meeting open in the detail view follows its folder when that is renamed.
        meetingStore.onRename = { [weak self] old, new in
            if self?.mainModel.openMeeting == old { self?.mainModel.openMeeting = new }
        }
        if MeetingNotifier.available { UNUserNotificationCenter.current().delegate = self }
        // A meeting the app didn't finish (crash, quit while recording): transcribe its audio now.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.meetings.recoverInterrupted() }

        applyTrigger()
        dictation.warmUp()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Permissions.remember(finishedSetup: false) // allowed in System Settings a moment ago
            self?.refreshTrigger()
        }

        // The card hears the saved key in its own window's events, which needs no Input Monitoring.
        NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .keyUp]) { [weak self] event in
            guard let self, self.cardWindow?.isKeyWindow == true,
                  // A press the card took keeps its release, whatever the card shows by then.
                  self.keys.cardHoldsPress || self.dictation.isRecordingOnCard || (!self.cardModel.pasteSteps && self.firstRun.card == .dictate) else { return event }
            return self.keys.cardEvent(event)
        }

        installMainMenu()
        modelChanges.async { [models] in models.shareBundledModel() }
        let complete = firstRun.complete
        Permissions.remember(finishedSetup: complete)
        let lost = Permissions.isLost(.accessibility) || Permissions.isLost(.inputMonitoring)
        let lastBuild = UserDefaults.standard.string(forKey: Key.lastBuild)
        UserDefaults.standard.set(ModelStore.buildStamp, forKey: Key.lastBuild)
        if firstRun.opensAtLaunch {
            showCard()
        } else if FirstRun.opensAfterUpdate(complete: complete, permissionLost: lost, build: ModelStore.buildStamp, lastBuild: lastBuild) {
            Diagnostics.log("a permission from before this build is off: showing the card")
            showCard()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Opening VoiceType again while it runs (Finder, Spotlight, Launchpad) shows its window, as other
    /// apps do. Without this a menu-bar app does nothing visible.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if firstRun.opensAtLaunch { showCard() } else { showMainWindow() }
        return false
    }

    /// whisper.cpp's Metal backend aborts the process at exit if a model is still loaded.
    func applicationWillTerminate(_ notification: Notification) {
        scratchpad.saveNow()
        dictation.unmuteAndWait()
        speech.releaseAndWait()
    }

    /// Key commands while a VoiceType window is in front (a menu-bar app shows no menus): ⌘, ⌘Q ⌘W ⌘M,
    /// and the Edit commands, without which ⌘C / ⌘V / ⌘Z do nothing in the app's text fields.
    private func installMainMenu() {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            holder.submenu = menu
            main.addItem(holder)
        }
        func item(_ title: String, _ action: Selector?, _ key: String, _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            return i
        }
        let settings = item("Settings…", #selector(openSettings), ",")
        settings.target = self
        submenu("VoiceType", [
            settings, .separator(),
            item("Hide VoiceType", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:)), ""),
            .separator(),
            item("Quit VoiceType", #selector(NSApplication.terminate(_:)), "q"),
        ])
        submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        submenu("View", MainModel.Section.allCases.map {
            let page = item($0.title, #selector(openPage), "\($0.number)")
            page.target = self
            page.representedObject = $0
            return page
        } + [.separator(), item("Show or Hide Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control])])
        let window = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        windowMenu.addItem(item("Close", #selector(NSWindow.performClose(_:)), "w"))
        window.submenu = windowMenu
        main.addItem(window)
        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
    }

    /// Quitting mid-meeting stops and saves it, and waits (up to 15 s) for the transcript to finish.
    /// If it takes longer, the audio is on disk and the next launch transcribes it.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let wait = meetings.prepareToQuit { NSApp.reply(toApplicationShouldTerminate: true) }
        return wait ? .terminateLater : .terminateNow
    }

    // MARK: trigger key -> gesture -> dictation

    var activeKey: TriggerKey? { keys.activeKey }
    /// Why other apps don't hear the saved key. The card still does, and so does "Start hands-free".
    var keyProblem: String? {
        TriggerKey.current.problem(active: activeKey != nil, inputMonitoring: KeyMonitor.hasInputMonitoring)
    }

    func applyTrigger() {
        keys.start(TriggerKey.current)
        mainModel.refresh += 1
    }

    func refreshTrigger() {
        // Not during a press: its release must arrive the way the press did.
        guard !dictation.isRecording else { return }
        let running = keys.tapRunning
        guard running != KeyMonitor.hasInputMonitoring || activeKey == nil else { return }
        let before = (activeKey, running)
        keys.start(TriggerKey.current)
        if (activeKey, keys.tapRunning) != before { mainModel.refresh += 1 }
    }

    private func send(_ event: TriggerGesture.Event) {
        // A double-tap may be as slow as a double-click (System Settings → Mouse/Trackpad), within reason.
        gesture.doubleTapWindow = min(max(NSEvent.doubleClickInterval, 0.35), 0.6)
        let effects = gesture.handle(event)
        effects.forEach(apply)
        scheduleDeadline()
    }

    private func apply(_ effect: TriggerGesture.Effect) {
        switch effect {
        case .begin:
            if !dictation.begin(onCard: NSApp.isActive && cardWindow?.isKeyWindow == true) { gesture.reset() }
        case .becameHold:
            dictation.kept()
        case .becameHandsFree:
            guard dictation.isRecording else { gesture.reset(); return }
            dictation.enterHandsFree()
            flowBar.model.elapsed = 0
            flowBar.set(.handsFree)
            elapsedTimer?.invalidate()
            elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                guard let self, let start = self.dictation.startedAt else { return }
                self.flowBar.model.elapsed = Int(Date().timeIntervalSince(start))
            }
        case .finish:
            stopTimers()
            dictation.finish()
        case .cancel:
            stopTimers()
            dictation.cancel()
            flowBar.set(.idle)
        }
    }

    private func scheduleDeadline() {
        deadlineTimer?.invalidate()
        guard let deadline = gesture.nextDeadline else { return }
        let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime) + 0.005
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            // Queued, so a key press already on its way to the main thread is handled first and a
            // second tap that arrived in time is never mistaken for "no second tap".
            DispatchQueue.main.async { self?.send(.tick(ProcessInfo.processInfo.systemUptime)) }
        }
        RunLoop.main.add(timer, forMode: .common) // also while a menu is open
        deadlineTimer = timer
    }

    private func stopTimers() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    private func dictationState(_ s: Dictation.State) {
        refreshIcon()
        if cardWindow?.isVisible == true { cardModel.refresh += 1 }
        switch s {
        case .listening:
            yieldShownNotice(onlyDismissible: false)
            flowBar.set(dictation.handsFree ? .handsFree : .listening)
        case .transcribing, .polishing:
            flowBar.set(.typing)
        case .idle:
            if flowBar.model.phase != .notice { flowBar.set(.idle) }
            if !noticeQueue.isEmpty {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.showNextNotice() }
            }
        }
    }

    // MARK: meetings

    private func meetingPhase(_ p: MeetingController.Phase) {
        if p != .idle, callOffer != nil { withdrawCallOffer() } // started another way (shortcut, menu)
        // A "Stop recording?" card on screen about the meeting that just stopped: gone now.
        if flowBar.model.phase == .notice, let shown = shownNotice, flowBar.model.notice == shown.notice.text, shown.notice.valid?() == false {
            shownNotice = nil
            flowBar.set(.idle)
            DispatchQueue.main.async { [weak self] in self?.showNextNotice() }
        }
        refreshIcon()
        applyCaptureHiding()
        if p == .idle { flowBar.setMeeting(nil) } else { updateMeetingBar() }
        mainModel.refresh += 1
        // A call that started while the last meeting was wrapping up: offer it now.
        if p == .idle, let app = missedCall, calls.activeCall == app {
            missedCall = nil
            callEvent(.started(app))
        }
    }

    /// While a meeting records (and the setting is on), the flow bar and every VoiceType window ask
    /// macOS to be left out of screen shares and recordings. Also called when the setting changes.
    func applyCaptureHiding() {
        captureHidden = meetings.isActive && UserDefaults.standard.bool(forKey: Key.meetingHideFromCapture)
        flowBar.hideFromCapture(captureHidden)
        for w in NSApp.windows { w.sharingType = captureHidden ? .none : .readOnly }
    }

    private func updateMeetingBar() {
        guard meetings.isActive else { return }
        let micOnly = meetings.systemAudio == .silent || meetings.systemAudio == .unavailable
        flowBar.setMeeting(.init(elapsed: meetings.elapsed, words: meetings.words, title: meetings.title,
                                 wrappingUp: meetings.phase == .finishing, micOnly: micOnly))
    }

    /// Notices with an action (meetings, calls, Dictionary) take turns: they wait while a dictation
    /// is using the flow bar or another one is showing, so a call prompt is never replaced.
    private func meetingNotice(_ n: MeetingController.Notice) {
        if n.dismiss != nil,
           shownNotice?.notice.text == n.text || noticeQueue.contains(where: { $0.notice.text == n.text }) { return }
        noticeQueue.append(QueuedNotice(notice: n))
        showNextNotice()
    }

    /// Shows a short dictation or setup notice directly on the flow bar, saving any active dismissible
    /// prompt first and resuming the notice queue when this notice hides.
    private func directNotice(_ text: String, action: String? = nil, onAction: (() -> Void)? = nil,
                              seconds: TimeInterval = 4, then: @escaping () -> FlowModel.Phase = { .idle }) {
        yieldShownNotice(onlyDismissible: false)
        if let onAction {
            flowBar.model.onNoticeAction = { [weak self] in
                onAction()
                self?.flowBar.set(.idle)
                self?.showNextNotice()
            }
        }
        flowBar.notice(text, action: onAction == nil ? nil : action, seconds: seconds) { [weak self] in
            let next = then()
            if next == .idle {
                DispatchQueue.main.async { self?.showNextNotice() }
            }
            return next
        }
    }

    /// Saves an unanswered dismissible prompt (at most once) when dictation or a call card needs the bar.
    /// Returns true if a shown notice was yielded.
    @discardableResult
    private func yieldShownNotice(onlyDismissible: Bool) -> Bool {
        guard flowBar.model.phase == .notice, var active = shownNotice else {
            if !onlyDismissible { shownNotice = nil }
            return false
        }
        if onlyDismissible && active.notice.dismiss == nil { return false }
        shownNotice = nil
        if active.notice.dismiss != nil, !active.requeued {
            active.requeued = true
            noticeQueue.insert(active, at: 0)
        }
        return true
    }

    private func showNextNotice() {
        noticeQueue.removeAll { $0.notice.valid?() == false } // about a meeting or entry that has moved on
        guard dictation.state == .idle, flowBar.model.phase != .notice, flowBar.model.phase != .call, !noticeQueue.isEmpty else { return }
        let queued = noticeQueue.removeFirst()
        let n = queued.notice
        shownNotice = queued
        let run = n.run
        let dismiss = n.dismiss
        flowBar.model.onNoticeAction = { [weak self] in
            self?.shownNotice = nil
            run?()
            self?.flowBar.set(.idle) // done with it (back to the meeting pill, if any)
            self?.showNextNotice()
        }
        flowBar.model.onNoticeDismiss = { [weak self] in
            self?.shownNotice = nil
            dismiss?()
            self?.flowBar.set(.idle)
            self?.showNextNotice()
        }
        flowBar.notice(n.text, action: n.run == nil ? nil : n.action, dismissible: n.dismiss != nil,
                       dismissHelp: n.dismissHelp, seconds: n.seconds) { [weak self] in
            self?.shownNotice = nil
            DispatchQueue.main.async { self?.showNextNotice() }
            return .idle
        }
    }

    private func meetingFinished(_ e: MeetingStore.Entry) {
        mainModel.refresh += 1
        let info = e.info
        if info.status == .partial {
            meetingNotice(.init(text: "Transcript ready, but parts couldn’t be transcribed (audio kept)", action: "Open",
                                run: { [weak self] in self?.showMeeting(e.id) }, seconds: 10))
            return
        }
        if info.status == .failed {
            meetingNotice(.init(text: "The meeting transcript failed", action: "Open", run: { [weak self] in self?.showMeeting(e.id) }, seconds: 8))
            return
        }
        if MeetingLimit.looksAccidental(words: info.wordCount, seconds: info.durationSeconds) {
            meetingNotice(.init(text: "Started by mistake? Only \(info.wordCount) words", action: "Discard", run: { [weak self] in
                guard let self else { return }
                // Still that meeting (a folder name can be reused after a rename), and nothing is using it.
                guard let now = self.meetingStore.entry(e.id), now.info.startedAt == e.info.startedAt,
                      self.meetings.discardable(e.id) else { return }
                if self.mainModel.openMeeting == e.id { self.mainModel.openMeeting = nil }
                self.meetings.discard(now)
            }, seconds: 10))
            return
        }
        let why: String
        switch info.stopReason {
        case .sleep?: why = ": stopped when your Mac went to sleep"
        case .maxLength?: why = ": stopped at the length limit"
        case .lowDisk?: why = ": stopped, disk almost full"
        case .callEnded?: why = ": the call ended"
        default: why = ""
        }
        meetingNotice(.init(text: "Transcript ready\(why)", action: "Open", run: { [weak self] in self?.showMeeting(e.id) }, seconds: 8))
        MeetingNotifier.post(title: "Transcript ready", body: "\(info.title) · \(MeetingDates.duration(info.durationSeconds)) · \(info.wordCount.formatted()) words",
                             meetingID: e.id)
    }

    // MARK: learning from corrections

    private func learned(_ found: CorrectionLearner.Result) {
        let entries = found.auto.filter { !AppSettings.isUnlearned($0) }
        if !entries.isEmpty {
            let before = AppSettings.dictionary
            let dict = entries.reduce(before) { $0.learning($1) }
            AppSettings.dictionary = dict
            Diagnostics.log("learned \(entries.count) dictionary entr\(entries.count == 1 ? "y" : "ies")")
            let added = dict.entries.filter { !before.entries.contains($0) }
            AppSettings.markLearned(added)
            // One fix shows what it changes: “hai” → “hai.a” is plainly a slip, “hai.a” alone wasn't.
            let names = entries.count == 1 ? "“\(entries[0].from)” → “\(entries[0].to)”"
                : entries.map { "“\($0.to)”" }.joined(separator: ", ")
            let undo = { [weak self] in
                // Back to exactly what it was, unless the Dictionary was edited since (then only this lesson
                // is taken back). Either way it isn't learned again.
                if AppSettings.dictionary == dict {
                    AppSettings.dictionary = before
                } else {
                    var d = AppSettings.dictionary
                    for x in added { d = d.minus(x.from) }
                    for x in before.entries where !dict.entries.contains(x) { d = d.plus(x) }
                    AppSettings.dictionary = d
                }
                AppSettings.unlearn(entries + added)
                self?.mainModel.entries = AppSettings.dictionary.entries
            }
            mainModel.entries = dict.entries // the Dictionary tab shows it at once
            // Through the meeting-notice path: it waits while a dictation has the flow bar.
            meetingNotice(.init(text: "Added \(names) to Dictionary", action: "Undo", run: undo, seconds: 10))
        } else if !found.auto.isEmpty {
            Diagnostics.log("learned nothing: those fixes were undone before")
        }

        // Option A: replacing a real word asks with one click instead of adding silently.
        let prompts = found.ask.filter { !AppSettings.isUnlearned($0) }
        for entry in prompts {
            let add: () -> Void = { [weak self] in
                let updated = AppSettings.dictionary.plus(entry)
                AppSettings.dictionary = updated
                self?.mainModel.entries = updated.entries
                Diagnostics.log("learned 1 dictionary entry (confirmed)")
            }
            let dismiss: () -> Void = {
                AppSettings.unlearn([entry])
                Diagnostics.log("dismissed 1 dictionary suggestion")
            }
            let stillNeeded: () -> Bool = {
                !AppSettings.isUnlearned(entry) && !AppSettings.dictionary.entries.contains {
                    $0.from.lowercased() == entry.from.lowercased() && $0.to == entry.to
                }
            }
            meetingNotice(.init(text: "Add “\(entry.from)” → “\(entry.to)” to Dictionary?",
                                action: "Add", run: add, dismiss: dismiss,
                                dismissHelp: "Don’t ask again for this word", seconds: 12, valid: stillNeeded))
        }

        // Reverting a Dictionary-made real word offers to remove that entry with one click.
        for entry in found.remove {
            let remove: () -> Void = { [weak self] in
                let updated = AppSettings.dictionary.minus(entry.from)
                AppSettings.dictionary = updated
                AppSettings.unlearn([entry])
                self?.mainModel.entries = updated.entries
                Diagnostics.log("removed 1 dictionary entry (confirmed)")
            }
            let keep: () -> Void = {
                Diagnostics.log("kept 1 dictionary entry")
            }
            let stillPresent: () -> Bool = {
                AppSettings.dictionary.entries.contains {
                    $0.from.lowercased() == entry.from.lowercased() && $0.to == entry.to
                }
            }
            meetingNotice(.init(text: "Remove “\(entry.from)” → “\(entry.to)” from Dictionary?",
                                action: "Remove", run: remove, dismiss: keep,
                                dismissHelp: "Keep in Dictionary", seconds: 12, valid: stillPresent))
        }
    }

    // MARK: calls in other apps

    /// Starts or stops the call detector to match Settings › Meetings.
    func applyCallDetection() {
        let mode = UserDefaults.standard.string(forKey: Key.meetingCallDetection) ?? "ask"
        if mode == "off" {
            calls.stop()
            missedCall = nil
            if callOffer != nil { withdrawCallOffer() }
        } else {
            calls.start()
        }
    }

    private func callEvent(_ event: CallWatch.Event) {
        let mode = UserDefaults.standard.string(forKey: Key.meetingCallDetection) ?? "ask"
        guard mode != "off" else { return }
        Diagnostics.log("call: \(event), mode \(mode), meeting \(meetings.phase)")
        switch event {
        case .started(let app):
            askedToStop = false
            guard meetings.phase == .idle else {
                // The next call, in another app: the recorded one, with its mic closed for a while, is over.
                if meetings.isRecording, meetings.startedForCall, let recorded = recordedCall, recorded != app, !recorded.isBrowser {
                    meetings.stop(.callEnded)
                }
                // A recording started by hand stays one: when this call ends it asks, it never stops by
                // itself (an in-person meeting with a short call in it goes on).
                if meetings.phase == .finishing { missedCall = app }
                return
            }
            // A browser holding the mic may be voice typing or an AI voice chat: always ask.
            offerCall(app, autoStart: mode == "auto" && !app.isBrowser)
        case .ended(let app, let sure):
            if missedCall == app { missedCall = nil }
            if callOffer?.app == app { withdrawCallOffer() }
            guard meetings.isRecording else { return }
            // A recording of this call stops by itself: at once when the app has let go of the mic and
            // the sound, else once the others have also gone quiet (an app that releases the mic on mute
            // isn't a hang-up). A browser "call" or a recording started for something else asks.
            if meetings.startedForCall, recordedCall == app, !app.isBrowser, let id = meetings.currentID {
                if sure { meetings.stop(.callEnded) } else { stopWhenCallIsOver(app, id: id, checks: 0) }
            } else {
                askToStop(after: app)
            }
        }
    }

    /// How long the call card stays on screen (not counting time under the mouse or behind a dictation).
    static let callCardSeconds: TimeInterval = 20
    /// "Record automatically": the countdown on the card before recording starts.
    static let callAutoStartSeconds: TimeInterval = 10

    /// Shows the call card: Record or dismiss, or a countdown to recording. It waits while a
    /// dictation has the flow bar and comes back after it; afterwards the menu bar menu still offers
    /// "Record …" until the call ends.
    private func offerCall(_ app: CallApps.App, autoStart: Bool) {
        callOffer = (app, autoStart ? Self.callAutoStartSeconds : Self.callCardSeconds, autoStart)
        flowBar.model.onCallRecord = { [weak self] in self?.recordCall() }
        flowBar.model.onCallDismiss = { [weak self] in
            Diagnostics.log("call: card dismissed")
            self?.withdrawCallOffer()
        }
        let preempted = yieldShownNotice(onlyDismissible: true)
        refreshCallCard(preemptNotice: preempted)
        callTimer?.invalidate()
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.callTick(0.25) }
        RunLoop.main.add(t, forMode: .common)
        callTimer = t
    }

    private func callTick(_ step: TimeInterval) {
        guard var offer = callOffer else { return }
        guard flowBar.model.phase == .call, !flowBar.model.callHover else { return }
        offer.left -= step
        callOffer = offer
        guard offer.left <= 0 else { return refreshCallCard() }
        if offer.autoStart { recordCall() } else { withdrawCallOffer() }
    }

    private func refreshCallCard(preemptNotice: Bool = false) {
        guard let o = callOffer else { return flowBar.setCall(nil) }
        let n = Int(o.left.rounded(.up))
        let text = o.autoStart ? "Recording \(o.app.meetingTitle) in \(n) s"
            : o.app.isBrowser ? "Call started in \(o.app.name)" : "\(o.app.meetingTitle) started"
        flowBar.setCall(.init(text: text, countdown: o.autoStart ? n : nil), preemptNotice: preemptNotice)
    }

    /// Records the call on offer, or the one going on (menu bar menu).
    private func recordCall() {
        guard let app = callOffer?.app ?? calls.activeCall else { return }
        withdrawCallOffer()
        record(app)
    }

    private func record(_ app: CallApps.App) {
        recordedCall = app
        meetings.start(title: app.meetingTitle, forCall: true)
    }

    private func withdrawCallOffer() {
        callOffer = nil
        callTimer?.invalidate()
        callTimer = nil
        flowBar.setCall(nil)
        showNextNotice()
    }

    /// The meeting shortcut and menu item. Started during a call, the recording is that call's: it
    /// gets its name and stops when the call ends.
    func toggleMeetingRecording() {
        if meetings.phase == .idle, let app = calls.activeCall, !app.isBrowser {
            withdrawCallOffer()
            record(app)
        } else {
            meetings.toggle()
        }
    }

    /// The recorded call's mic has been closed for a while but the app still plays sound: stop once the
    /// others have also been quiet for 20 s, or 2 minutes for an app that closes the mic on mute (you may
    /// be listening). Checks every 10 s, the first kind for up to 3 minutes and then asks; the call
    /// coming back, or a stop, ends the checking (the app closing its sound, or the next call, stops it sooner).
    private func stopWhenCallIsOver(_ app: CallApps.App, id: String, checks: Int) {
        guard meetings.isRecording, meetings.currentID == id, meetings.startedForCall, calls.activeCall == nil else { return }
        let quiet = meetings.secondsSinceOthersHeard
        // Never heard the others (no system audio): can't tell the call is over, so ask.
        if quiet.isFinite, quiet > (app.closesMicOnMute ? 120 : 20) { meetings.stop(.callEnded); return }
        guard app.closesMicOnMute || checks < 18, quiet.isFinite else { return askToStop(after: app) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.stopWhenCallIsOver(app, id: id, checks: checks + 1) }
    }

    /// "Call in … ended. Stop recording?" for the meeting recording now. The card can wait behind a
    /// dictation and stays a while: it is dropped, and Stop does nothing, once that meeting has
    /// stopped, so it can never stop a newer one.
    private func askToStop(after app: CallApps.App) {
        guard !askedToStop, meetings.isRecording, let id = meetings.currentID else { return }
        askedToStop = true
        let same = { [weak self] in self?.meetings.isRecording == true && self?.meetings.currentID == id }
        meetingNotice(.init(text: "Call in \(app.name) ended. Stop recording?", action: "Stop",
                            run: { [weak self] in if same() { self?.meetings.stop() } }, seconds: Self.callCardSeconds, valid: same))
    }

    /// The Meetings tab, opened on one meeting.
    func showMeeting(_ id: String) {
        mainModel.openMeeting = id
        mainModel.meetingTitleDraft = meetingStore.entry(id)?.info.title ?? ""
        mainModel.meetingFind = ""
        showMainWindow(.meetings)
    }

    // MARK: notifications

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let id = response.notification.request.content.userInfo["meeting"] as? String, !id.isEmpty {
            DispatchQueue.main.async { self.showMeeting(id) }
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    private func deliver(_ text: String, appName: String?) {
        lastText = text
        lastApp = appName
        let learn = UserDefaults.standard.bool(forKey: Key.learnCorrections)
        // Not VoiceType's own fields (a Scratchpad note): the watch reads them from a background queue.
        let field = learn ? Inserter.focusedField().flatMap { f -> Inserter.Field? in
            var pid: pid_t = 0
            return AXUIElementGetPid(f.element, &pid) == .success && pid == ProcessInfo.processInfo.processIdentifier ? nil : f
        } : nil
        if field == nil {
            corrections.finish() // the last dictation's edits are judged now (a watched one: in `watch`)
            if learn { Diagnostics.log("corrections: no readable text field in \(appName ?? "?"): \(Inserter.lastMiss)") }
        }
        switch Inserter.insert(text) {
        case .pasted:
            if let field {
                corrections.watch(field, typed: text) { [weak self] learned in self?.learned(learned) }
            }
        case .copiedOnly:
            // Copy and ⌘V is a complete way to work. The card offers "Paste automatically".
            directNotice("Copied. Press ⌘V to paste", action: "Auto-paste…", onAction: { [weak self] in self?.showCard() })
        }
    }

    // MARK: menu bar

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // Nothing to say when all is well; only the one thing that needs fixing, and where.
        if let problem = setupProblem {
            menu.addItem(item("\(problem). Try dictation…", #selector(openCard)))
            menu.addItem(.separator())
        }

        if let lastText {
            menu.addItem(viewItem(lastDictationView(lastText)))
            menu.addItem(.separator())
        }
        menu.addItem(viewItem(languageView()))
        if UserDefaults.standard.string(forKey: Key.language) != "en" {
            let t = item("Translate to English", #selector(toggleTranslate))
            t.state = UserDefaults.standard.bool(forKey: Key.translate) ? .on : .off
            menu.addItem(t)
        }
        menu.addItem(.separator())

        let handsFree = item(dictation.isRecording ? "Finish dictation" : "Start hands-free", #selector(menuDictation))
        if KeyMonitor.handsFreeShortcutOn { // shown as a hint; the shortcut itself works everywhere
            handsFree.keyEquivalent = " "
            handsFree.keyEquivalentModifierMask = [.shift, .option]
        }
        menu.addItem(handsFree)
        // A call going on and nothing recording: the call card's offer stays here for the whole call.
        if meetings.phase == .idle, let call = calls.activeCall {
            menu.addItem(item("Record \(call.meetingTitle)", #selector(menuRecordCall)))
        }
        let meeting: NSMenuItem
        switch meetings.phase {
        case .idle: meeting = item("Start meeting recording", #selector(toggleMeeting))
        case .recording: meeting = item("Stop meeting recording (\(FlowBarView.clock(meetings.elapsed)))", #selector(toggleMeeting))
        case .finishing:
            meeting = NSMenuItem(title: "Transcribing the meeting…", action: nil, keyEquivalent: "")
            meeting.isEnabled = false
        }
        if meetings.phase != .finishing, KeyMonitor.meetingShortcutOn { // a hint; the shortcut works everywhere
            meeting.keyEquivalent = "r"
            meeting.keyEquivalentModifierMask = [.control, .option]
        }
        menu.addItem(meeting)
        let sounds = item("Play start/stop sounds", #selector(toggleSounds))
        sounds.state = UserDefaults.standard.bool(forKey: Key.sounds) ? .on : .off
        menu.addItem(sounds)
        let key = activeKey?.short ?? "dictation key"
        menu.addItem(item(keys.isPaused ? "Resume \(key)" : "Pause \(key) for 1 hour", #selector(togglePause)))
        menu.addItem(.separator())
        menu.addItem(item("New Scratchpad note", #selector(newScratchpadNote)))
        menu.addItem(item("Meetings…", #selector(openMeetings)))
        menu.addItem(item("Try dictation…", #selector(openCard)))
        menu.addItem(item("Open VoiceType…", #selector(openMain)))
        menu.addItem(item("Settings…", #selector(openSettings), key: ","))
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    private static let menuWidth: CGFloat = 300
    private static let languages = [("en", "English"), ("hi", "हिंदी"), ("auto", "Both")]

    /// A menu row drawn by a view (AppKit controls keep working while the menu is open).
    private func viewItem(_ content: NSStackView) -> NSMenuItem {
        content.translatesAutoresizingMaskIntoConstraints = false
        content.widthAnchor.constraint(equalToConstant: Self.menuWidth).isActive = true
        let container = NSView(frame: NSRect(origin: .zero, size: NSSize(width: Self.menuWidth, height: content.fittingSize.height)))
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.topAnchor.constraint(equalTo: container.topAnchor),
        ])
        let i = NSMenuItem()
        i.view = container
        return i
    }

    /// "Last dictation · Slack", the text (two lines at most), and Paste again / Copy.
    private func lastDictationView(_ text: String) -> NSStackView {
        let meta = NSTextField(labelWithString: "Last dictation\(lastApp.map { " · \($0)" } ?? "")")
        meta.font = .systemFont(ofSize: 11, weight: .medium)
        meta.textColor = .secondaryLabelColor
        let body = NSTextField(wrappingLabelWithString: text)
        body.font = .menuFont(ofSize: 0)
        body.maximumNumberOfLines = 2
        body.cell?.truncatesLastVisibleLine = true
        body.preferredMaxLayoutWidth = Self.menuWidth - 28
        body.isSelectable = false
        let buttons = NSStackView(views: [menuButton("Paste again", #selector(pasteAgain)), menuButton("Copy", #selector(copyLast))])
        buttons.spacing = 6
        let stack = NSStackView(views: [meta, body, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 14, bottom: 8, right: 14)
        return stack
    }

    private func menuButton(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .small
        b.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        return b
    }

    /// "Language" with the three choices one click away.
    private func languageView() -> NSStackView {
        let label = NSTextField(labelWithString: "Language")
        label.font = .menuFont(ofSize: 0)
        let picker = NSSegmentedControl(labels: Self.languages.map(\.1), trackingMode: .selectOne, target: self, action: #selector(languagePicked(_:)))
        picker.controlSize = .small
        picker.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        picker.setAccessibilityLabel("Language")
        let current = UserDefaults.standard.string(forKey: Key.language) ?? "en"
        picker.selectedSegment = Self.languages.firstIndex { $0.0 == current } ?? 0
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.addView(label, in: .leading)
        stack.addView(picker, in: .trailing)
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 14, bottom: 4, right: 14)
        return stack
    }

    @objc private func pasteAgain() {
        statusItem.menu?.cancelTracking()
        guard let lastText else { return }
        // Let the menu close and focus return to the app first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.deliver(lastText, appName: self.lastApp) }
    }

    @objc private func copyLast() {
        statusItem.menu?.cancelTracking()
        guard let lastText else { return }
        Inserter.copy(lastText)
    }

    @objc private func languagePicked(_ sender: NSSegmentedControl) {
        guard Self.languages.indices.contains(sender.selectedSegment) else { return }
        UserDefaults.standard.set(Self.languages[sender.selectedSegment].0, forKey: Key.language)
        dictation.warmUp()
    }

    @objc private func toggleSounds() {
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: Key.sounds), forKey: Key.sounds)
    }

    @objc private func toggleTranslate() {
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: Key.translate), forKey: Key.translate)
        dictation.warmUp()
    }

    @objc private func openCard() { showCard() }

    @objc func menuDictation() {
        if dictation.isRecording { send(.stopButton) } else { gesture.startHandsFree().forEach(apply) }
    }

    @objc private func openMain() { showMainWindow() }

    @objc private func openSettings() { showSettings() }

    @objc private func openMeetings() { showMainWindow(.meetings) }

    @objc private func openPage(_ item: NSMenuItem) { showMainWindow(item.representedObject as? MainModel.Section) }

    @objc private func newScratchpadNote() {
        showMainWindow(.scratchpad)
        scratchpad.newNote()
    }

    @objc private func toggleMeeting() { toggleMeetingRecording() }

    @objc private func menuRecordCall() { recordCall() }

    @objc func togglePause() {
        keys.pausedUntil = keys.isPaused ? nil : Date().addingTimeInterval(3600)
    }

    /// Red mic while dictating, a red record symbol while a meeting records.
    private func refreshIcon() {
        let listening = dictation.state == .listening
        let meeting = meetings.phase == .recording
        let img = NSImage(systemSymbolName: listening ? "mic.fill" : meeting ? "record.circle" : "mic", accessibilityDescription: "VoiceType")
        img?.isTemplate = true
        statusItem.button?.image = img
        statusItem.button?.contentTintColor = listening || meeting ? .systemRed : nil
    }

    // MARK: windows

    /// The bundle does not move while the app runs.
    private static let temporaryLocation = ModelRoots.temporaryLocation(Bundle.main.bundlePath)

    var firstRun: FirstRun {
        FirstRun(temporaryLocation: Self.temporaryLocation,
                 modelReady: models.isReady(.vad) && models.isReady(SpeechModelInfo.slot(self)),
                 microphone: Permissions.microphone, complete: UserDefaults.standard.bool(forKey: Key.firstRunDone))
    }

    /// The one line for the menu bar and the main window. Copy and ⌘V is a way to work, not a problem.
    var setupProblem: String? { firstRun.blocker ?? keyProblem }

    var isPaused: Bool { keys.isPaused }

    /// Brings `w` up on the Space you're looking at, including over a full-screen app, instead of
    /// switching back to the desktop the window was first opened on (or, with "switch to a Space with
    /// open windows" off, opening it out of sight there). Its green button still gives it a full-screen
    /// Space of its own (`.fullScreenAuxiliary` would stop that).
    private func showOnCurrentSpace(_ w: NSWindow) {
        w.collectionBehavior.insert([.moveToActiveSpace, .fullScreenPrimary])
        w.sharingType = captureHidden ? .none : .readOnly
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    /// The window with the sidebar, on the page it was left on or on `section`.
    func showMainWindow(_ section: MainModel.Section? = nil) {
        if let section { mainModel.section = section }
        if mainWindow == nil {
            let size = NSSize(width: 940, height: 640)
            let w = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            let split = MainSplitController(app: self, model: mainModel) { [weak self] in self?.showSettings() }
            w.contentViewController = split
            split.attachToolbar(to: w)
            w.setContentSize(size)
            w.isReleasedWhenClosed = false
            w.center()
            w.setFrameAutosaveName("VoiceTypeMainV3") // V3: wider, with the sidebar
            mainWindow = w
            // Live drafts only while the window can be seen (closed, minimised or covered: none).
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { [weak self, weak w] _ in
                self?.meetings.mainWindowVisible(w?.occlusionState.contains(.visible) ?? false)
            }
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                self?.meetings.mainWindowVisible(false)
            }
        }
        mainModel.refresh += 1
        mainWindow.map(showOnCurrentSpace)
        // Shown now, unless it opens fully covered: the occlusion state settles on the next turn.
        meetings.mainWindowVisible(true)
        DispatchQueue.main.async { [weak self] in
            guard let self, let w = self.mainWindow else { return }
            self.meetings.mainWindowVisible(w.isVisible && w.occlusionState.contains(.visible))
        }
    }

    func showSettings() {
        if settingsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 620),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "Settings"
            w.contentViewController = NSHostingController(rootView: SettingsPane(app: self, model: mainModel, history: history))
            w.setContentSize(NSSize(width: 560, height: 620))
            w.isReleasedWhenClosed = false
            w.center()
            w.setFrameAutosaveName("VoiceTypeSettings")
            settingsWindow = w
        }
        mainModel.refresh += 1
        settingsWindow.map(showOnCurrentSpace)
    }

    /// The first-run card. Also "Try dictation…" in the menu, and where every setup notice leads.
    func showCard() {
        if cardWindow == nil {
            let host = NSHostingController(rootView: CardView(app: self, model: cardModel))
            let w = NSWindow(contentViewController: host)
            w.styleMask = [.titled, .closable]
            w.title = "VoiceType"
            w.isReleasedWhenClosed = false
            w.setContentSize(host.view.fittingSize) // before center(): a window not yet laid out centres as if it were empty
            w.center()
            cardWindow = w
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                self?.cardClosed()
            }
            NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: w, queue: .main) { [weak self] _ in
                self?.keys.cardResignedKey()
            }
        }
        if cardWindow?.isVisible != true {
            cardModel.text = ""
            cardModel.pasteSteps = false
        }
        keys.pausedUntil = nil // the card says "hold the key and speak": a paused key would make that untrue
        cardModel.refresh += 1
        cardWindow.map(showOnCurrentSpace)
        cardModel.start(self)
    }

    func closeCard() { cardWindow?.close() }

    /// A system dialog (the microphone question) gives the keyboard back to the app that was in
    /// front before it. For a menu-bar app that is never VoiceType, and the card would not hear the key.
    func focusCard() {
        if cardWindow?.isVisible == true { cardWindow.map(showOnCurrentSpace) }
    }

    private func cardClosed() {
        cardModel.stop()
        // Its words would have nowhere to go, or would show up on the card when it opens again.
        if dictation.isRecordingOnCard { send(.cancelButton) } else if dictation.isBusyOnCard { dictation.cancel() }
        if firstRun.completesOnClose { completeFirstRun() }
    }

    private func completeFirstRun() {
        guard !UserDefaults.standard.bool(forKey: Key.firstRunDone) else { return }
        UserDefaults.standard.set(true, forKey: Key.firstRunDone)
        cardModel.refresh += 1
    }

    /// Auto-paste is optional. From macOS 27.3 its switch is several steps deep, so the card lists
    /// them; the trust request comes first so that VoiceType is in the list the steps lead to.
    func askAutoPaste() {
        guard Permissions.usesProtectionOverride else {
            Permissions.request(.accessibility) { [weak self] in self?.cardModel.refresh += 1; self?.mainModel.refresh += 1 }
            return
        }
        Inserter.requestTrust()
        showCard()
        cardModel.pasteSteps = true
    }

    func applicationDidHide(_ notification: Notification) { cardModel.stop() }
    func applicationDidUnhide(_ notification: Notification) {
        if cardWindow?.isVisible == true { cardModel.start(self) }
    }

    /// Third-party notices shipped in the app bundle (Contents/Resources/THIRD_PARTY_NOTICES.txt).
    func showLicenses() {
        if licensesWindow == nil {
            let text = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "txt")
                .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
                ?? "THIRD_PARTY_NOTICES.txt is missing from this build. Build with scripts/build-dmg.sh to include it."
            let scroll = NSTextView.scrollableTextView()
            let tv = scroll.documentView as! NSTextView
            tv.isEditable = false
            tv.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            tv.textContainerInset = NSSize(width: 12, height: 12)
            tv.string = text
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 620),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            w.title = "Open-source licences"
            w.contentView = scroll
            w.isReleasedWhenClosed = false
            w.center()
            licensesWindow = w
        }
        licensesWindow.map(showOnCurrentSpace)
    }

    /// Opens the speech model's download in the user's browser. VoiceType itself has no network
    /// access (App Sandbox, no network entitlement); the browser does the download.
    func downloadModel() {
        NSWorkspace.shared.open(KnownModels.recommended.url)
    }

    func importModels(_ completion: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Import"
        panel.message = "Choose \(KnownModels.recommended.fileName) (in Downloads), or a models folder"
        panel.directoryURL = ModelStore.realHome.appendingPathComponent("Downloads", isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importModel(url, completion)
    }

    /// Checks and installs a model file or folder: chosen in the Open panel, or dropped on the card.
    func importModel(_ url: URL, _ completion: @escaping (String) -> Void) {
        completion("Checking and copying the model…")
        changeModel({
            // A dropped file may need its sandbox access opened; for one from the Open panel this does nothing.
            let opened = url.startAccessingSecurityScopedResource()
            defer { if opened { url.stopAccessingSecurityScopedResource() } }
            return self.models.importItem(url)
        }, completion: completion)
    }

    func changeModel(_ change: @escaping () throws -> String, completion: @escaping (String) -> Void) {
        modelChanges.async {
            let report: String
            do { report = try change() } catch { report = error.localizedDescription }
            DispatchQueue.main.async {
                self.speech.release()
                completion(report)
                self.dictation.warmUp()
            }
        }
    }
}
