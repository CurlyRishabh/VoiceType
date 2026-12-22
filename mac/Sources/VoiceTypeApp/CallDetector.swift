import CoreAudio
import Foundation
import VoiceTypeCore

/// Notices when a call starts or ends in another app: every 2 s it asks Core Audio which processes
/// have their microphone input or their sound output running (no permission needed, nothing is
/// recorded) and keeps the call apps among them (Zoom, Teams, Slack, FaceTime, browsers for Meet…).
/// VoiceType itself is left out, so its own recording doesn't count as a call.
final class CallDetector {
    var onEvent: ((CallWatch.Event) -> Void)?

    private let queue = DispatchQueue(label: "call-detector", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var watch = CallWatch()
    private var devices: [AudioObjectID?] = []

    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
        activeCall = nil
        queue.async { self.watch = CallWatch() }
    }

    /// The call in progress, if one was seen (main thread reads a copy).
    private(set) var activeCall: CallApps.App?

    private func poll() {
        var (mic, sound) = Self.testCall().map { ($0, $0) } ?? Self.appsUsingAudio()
        // Muted by a dictation (Slack then closes the mic): still in the call.
        if let held = DictationMute.heldCall.withLock({ $0 }), !mic.contains(held) { mic.append(held) }
        let now = [AudioDevices.defaultInput, AudioDevices.defaultOutput]
        let event = watch.feed(mic: mic, sound: sound, now: ProcessInfo.processInfo.systemUptime, switched: now != devices)
        devices = now
        let active = watch.active
        DispatchQueue.main.async {
            guard self.timer != nil else { return } // stopped meanwhile
            self.activeCall = active
            if let event { self.onEvent?(event) }
        }
    }

    /// For testing the call card without a real call: `VOICETYPE_TEST_CALL="us.zoom.xos 10 60"` makes
    /// that app "use the mic" from 10 s to 60 s after launch (and nothing else counts meanwhile).
    private static let testCallSpec: (app: CallApps.App, from: Double, to: Double)? = {
        let parts = (ProcessInfo.processInfo.environment["VOICETYPE_TEST_CALL"] ?? "").split(separator: " ")
        guard parts.count == 3, let app = CallApps.app(bundleID: String(parts[0])),
              let from = Double(parts[1]), let to = Double(parts[2]) else { return nil }
        return (app, from, to)
    }()
    private static let launched = ProcessInfo.processInfo.systemUptime

    static func testCall() -> [CallApps.App]? {
        guard let t = testCallSpec else { return nil }
        let start = launched // set on first use: before the time is read
        let s = ProcessInfo.processInfo.systemUptime - start
        return s >= t.from && s < t.to ? [t.app] : []
    }

    /// Call apps with microphone input running right now, VoiceType excluded.
    static func appsUsingMic() -> [CallApps.App] { appsUsingAudio().mic }

    /// Call apps with microphone input, and with sound output, running right now, VoiceType excluded.
    static func appsUsingAudio() -> (mic: [CallApps.App], sound: [CallApps.App]) {
        let objects = AudioDevices.list(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, AudioObjectID(0))
        let me = getpid()
        var mic: [CallApps.App] = [], sound: [CallApps.App] = []
        for p in objects {
            func running(_ property: AudioObjectPropertySelector) -> Bool { (AudioDevices.get(p, property, UInt32(0)) ?? 0) != 0 }
            let input = running(kAudioProcessPropertyIsRunningInput), output = running(kAudioProcessPropertyIsRunningOutput)
            guard input || output,
                  AudioDevices.get(p, kAudioProcessPropertyPID, pid_t(0)) != me,
                  let bundle = AudioDevices.string(p, kAudioProcessPropertyBundleID),
                  let app = CallApps.app(bundleID: bundle) else { continue }
            if input, !mic.contains(app) { mic.append(app) }
            if output, !sound.contains(app) { sound.append(app) }
        }
        return (mic, sound)
    }
}
