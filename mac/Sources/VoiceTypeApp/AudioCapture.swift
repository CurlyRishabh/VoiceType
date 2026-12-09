import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import Synchronization
import VoiceTypeCore

/// Small Core Audio property helpers.
enum AudioDevices {
    static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func get<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T,
                                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
        var addr = address(selector, scope)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    static func device(_ selector: AudioObjectPropertySelector) -> AudioObjectID? {
        get(AudioObjectID(kAudioObjectSystemObject), selector, AudioObjectID(kAudioObjectUnknown)).flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
    }

    static var defaultInput: AudioObjectID? { device(kAudioHardwarePropertyDefaultInputDevice) }
    static var defaultOutput: AudioObjectID? { device(kAudioHardwarePropertyDefaultOutputDevice) }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func uid(_ device: AudioObjectID) -> String? { string(device, kAudioDevicePropertyDeviceUID) }
    static func name(_ device: AudioObjectID) -> String? { string(device, kAudioObjectPropertyName) }

    static func sampleRate(_ device: AudioObjectID) -> Double? {
        get(device, kAudioDevicePropertyNominalSampleRate, Float64(0)).flatMap { $0 > 0 ? $0 : nil }
    }

    static func isAlive(_ device: AudioObjectID) -> Bool { (get(device, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) ?? 0) != 0 }

    static func list<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T,
                                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [T] {
        var addr = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var out = [T](repeating: initial, count: Int(size) / MemoryLayout<T>.stride)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &out) == noErr else { return [] }
        return out
    }

    /// The formats of a device's input streams, in buffer-list order.
    static func inputFormats(_ device: AudioObjectID) -> [AudioStreamBasicDescription] {
        list(device, kAudioDevicePropertyStreams, AudioStreamID(0), scope: kAudioObjectPropertyScopeInput)
            .compactMap { get($0, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription()) }
    }

    /// VoiceType's own process as a Core Audio object (nil before it has ever used audio).
    static var ownProcess: AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    /// Calls `body` on `queue` whenever a property of `object` changes (removed again on deinit).
    final class Watch {
        private let object: AudioObjectID
        private var addr: AudioObjectPropertyAddress
        private let queue: DispatchQueue
        private let block: AudioObjectPropertyListenerBlock

        init(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
             queue: DispatchQueue, _ body: @escaping () -> Void) {
            self.object = object
            addr = AudioDevices.address(selector, scope)
            self.queue = queue
            block = { _, _ in body() }
            AudioObjectAddPropertyListenerBlock(object, &addr, queue, block)
        }

        deinit { AudioObjectRemovePropertyListenerBlock(object, &addr, queue, block) }
    }
}

struct CaptureError: LocalizedError {
    let errorDescription: String?
    init(_ what: String, _ status: OSStatus) { errorDescription = "\(what) (Core Audio error \(status))" }
    init(_ what: String) { errorDescription = what }
}

/// A channel's capture state for the meeting's no-audio watchdog (read on the main thread) and
/// for switching captures. "Opened" and "buffer received" are kept apart: opening a device again
/// says nothing about whether audio flows.
final class AudioClock: @unchecked Sendable {
    private let lastBuffer = Atomic<UInt64>(0)
    private let opened = Atomic<UInt64>(0)
    private let current = Atomic<Int>(0)

    static var now: UInt64 { AudioGetCurrentHostTime() }

    func markOpened() { opened.store(Self.now, ordering: .relaxed) }
    func markBuffer() { lastBuffer.store(Self.now, ordering: .relaxed) }

    /// Since the last buffer (or, before the first one, since the capture opened).
    var secondsSinceAudio: Double {
        let since = max(lastBuffer.load(ordering: .relaxed), opened.load(ordering: .relaxed)), now = Self.now
        return since == 0 || now < since ? 0 : Double(AudioConvertHostTimeToNanos(now - since)) / 1e9
    }

    /// A buffer arrived after `host` (host time).
    func hasBuffer(after host: UInt64) -> Bool { lastBuffer.load(ordering: .relaxed) > host }

    /// Whether capture `id`'s audio goes on. A newer capture takes over with its first buffer, so the
    /// old one keeps the channel going while a (slow, Bluetooth) device starts; older ones are dropped.
    func accept(_ id: Int) -> Bool {
        let cur = current.load(ordering: .relaxed)
        if id == cur { return true }
        guard id > cur else { return false }
        current.store(id, ordering: .relaxed)
        return true
    }
}

/// 16 kHz mono audio from a capture. `first`: the first buffer after the capture (re)started, so the
/// meeting can line it up exactly.
struct CapturedAudio {
    let samples: [Float]
    let peak: Float
    let hostTime: UInt64
    let first: Bool
}

/// Reads one Core Audio device's input with an IOProc and hands out 16 kHz mono Float32, stamped
/// with the host time it was captured at (so the two meeting channels line up).
///
/// The IOProc runs on Core Audio's real-time IO thread: it mixes the cycle to mono straight into a
/// fixed `CaptureRing` (no allocation, lock or dispatch there), and a timer on `work` drains the ring
/// and converts the sample rate, so a slow moment never makes the device drop a cycle (which would
/// also glitch dictation on the same mic). Several IOProcs on one device is a normal
/// Core Audio case (it is how several apps share a mic), so this runs alongside dictation's engine.
final class DeviceCapture {
    enum Channels {
        /// A microphone: its first channel, as dictation hears it.
        case first
        /// A tap inside an aggregate device: the average of the last `count` channels (see
        /// `Downmix.tailBuffers`); 0 = the last stream, whatever it holds.
        case tail(count: Int)
    }

    /// On `work`.
    var onAudio: ((CapturedAudio) -> Void)?
    /// The device's sample rate, stream layout or presence changed (on `control`).
    var onFormatChange: (() -> Void)?

    let device: AudioObjectID
    let id: Int
    private let channels: Channels
    private let clock: AudioClock
    private let work: DispatchQueue
    private let control: DispatchQueue
    private var procID: AudioDeviceIOProcID?
    /// Set before the IOProc starts, never changed after.
    private var ring: CaptureRing?
    private var drainTimer: DispatchSourceTimer?
    /// How often `work` empties the ring: short enough for the live text, long enough to batch
    /// several IO cycles (about 11 ms each) per wake-up.
    static let drainEvery: DispatchTimeInterval = .milliseconds(20)
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private var startedRate: Double?
    private var startedLayout: [UInt32] = []
    private var watches: [AudioDevices.Watch] = []
    private var firstPending = true // IO thread only, once started
    /// The device's rate or layout changed since it started (or it is gone): its buffers no longer
    /// match the converter, and would play at the wrong speed and shift the timeline. They are
    /// dropped until the capture is replaced (it stays stale even if the rate changes back); the
    /// new one's first buffer fills the gap with silence.
    private let stale = Atomic<Bool>(false)
    var isStale: Bool { stale.load(ordering: .relaxed) }
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1, interleaved: false)!

    init(device: AudioObjectID, channels: Channels, clock: AudioClock, label: String, control: DispatchQueue) {
        self.device = device
        self.channels = channels
        self.clock = clock
        id = Self.ids.add(1, ordering: .relaxed).newValue
        work = DispatchQueue(label: label, qos: .userInitiated)
        self.control = control
    }

    private static let ids = Atomic<Int>(0)

    /// What changed since it started (the device is gone, its rate, its stream layout), or nil.
    /// A value that couldn't be read at start, or can't be read now, counts as unknown, not changed.
    var changeReason: String? {
        if !AudioDevices.isAlive(device) { return "device \(device) is gone" }
        if let was = startedRate, let now = AudioDevices.sampleRate(device), now != was { return "sample rate \(Int(was)) → \(Int(now)) Hz" }
        let layout = AudioDevices.inputFormats(device).map(\.mChannelsPerFrame)
        if !startedLayout.isEmpty, !layout.isEmpty, layout != startedLayout { return "input streams \(startedLayout) → \(layout)" }
        return nil
    }

    /// Call on `control`.
    func start() throws {
        let formats = AudioDevices.inputFormats(device)
        // The HAL hands IOProcs 32-bit float; check rather than assume.
        if let bad = formats.first(where: { $0.mFormatID != kAudioFormatLinearPCM || $0.mFormatFlags & kAudioFormatFlagIsFloat == 0 || $0.mBitsPerChannel != 32 }) {
            throw CaptureError("Unsupported audio format (\(bad.mBitsPerChannel)-bit, flags \(bad.mFormatFlags))")
        }
        startedLayout = formats.map(\.mChannelsPerFrame)
        let rate = AudioDevices.sampleRate(device) ?? formats.first.map(\.mSampleRate) ?? 48_000
        startedRate = AudioDevices.sampleRate(device)
        if rate != Double(sampleRate) {
            sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)
            converter = sourceFormat.flatMap { AVAudioConverter(from: $0, to: target) }
        }
        // 2 s of mono at the device's rate: the reader drains every 20 ms, so it only fills if
        // `work` stalls that long. Cycles that don't fit are dropped, and the next one that does is
        // marked `first`, so the meeting pads exactly the lost time with silence.
        ring = CaptureRing(samples: Int(rate * 2))
        let changed: () -> Void = { [weak self] in
            guard let self else { return }
            if !self.isStale, let reason = self.changeReason {
                NSLog("VoiceType meeting: %@ dropping audio until it reopens (%@)", self.work.label, reason)
                self.stale.store(true, ordering: .relaxed)
            }
            self.onFormatChange?()
        }
        watches = [
            AudioDevices.Watch(device, kAudioDevicePropertyNominalSampleRate, queue: control, changed),
            AudioDevices.Watch(device, kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeInput, queue: control, changed),
            AudioDevices.Watch(device, kAudioDevicePropertyDeviceIsAlive, queue: control, changed),
        ]

        var procID: AudioDeviceIOProcID?
        // No queue: the block runs on the IO thread itself and only copies.
        var status = AudioDeviceCreateIOProcIDWithBlock(&procID, device, nil) { [weak self] _, input, inputTime, _, _ in
            self?.copyOut(input, inputTime)
        }
        guard status == noErr, let procID else { watches = []; throw CaptureError("Could not open the audio device", status) }
        self.procID = procID
        clock.markOpened()
        status = AudioDeviceStart(device, procID)
        guard status == noErr else {
            AudioDeviceDestroyIOProcID(device, procID)
            self.procID = nil
            watches = []
            throw CaptureError("Could not start the audio device", status)
        }
        // Strict: App Nap may not stretch it (the app has no window on screen during most meetings).
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: work)
        timer.schedule(deadline: .now() + Self.drainEvery, repeating: Self.drainEvery)
        timer.setEventHandler { [weak self] in self?.drain() }
        timer.resume()
        drainTimer = timer
    }

    /// Cycles still in the ring are dropped: at a device switch the new capture has taken over
    /// (see `copyOut`), and at the end of a meeting the pipeline is already sealed.
    func stop() {
        watches = []
        drainTimer?.cancel()
        drainTimer = nil
        guard let id = procID else { return }
        AudioDeviceStop(device, id)
        AudioDeviceDestroyIOProcID(device, id)
        procID = nil
    }

    deinit { stop() }

    /// IO thread: mix the cycle into the ring, and leave.
    private func copyOut(_ input: UnsafePointer<AudioBufferList>, _ time: UnsafePointer<AudioTimeStamp>) {
        guard !stale.load(ordering: .relaxed), let ring else { return }
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard list.count > 0 else { return }
        let range: Range<Int>
        switch channels {
        case .first:
            range = 0..<1
        case .tail(let count) where count > 0:
            // Never fall back to "all buffers": that would mix a headset's mic into Others.
            range = Downmix.tailBuffers(list, wanted: count) ?? (list.count - 1)..<list.count
        case .tail:
            range = (list.count - 1)..<list.count
        }
        guard let shape = Downmix.shape(list, range) else { return }
        let host = time.pointee.mFlags.contains(.hostTimeValid) ? time.pointee.mHostTime : AudioGetCurrentHostTime()
        let written: Bool
        if case .first = channels {
            written = ring.write(frames: shape.frames, hostTime: host, first: firstPending) { Downmix.first(list, 0, frame: $0) }
        } else {
            written = ring.write(frames: shape.frames, hostTime: host, first: firstPending) { Downmix.average(list, range, shape: shape, frame: $0) }
        }
        if !written {
            firstPending = true // the next cycle that fits is lined up exactly
        } else if firstPending {
            firstPending = false
            // Take the channel over now, on the IO thread: the old capture's cycles still waiting
            // for its drain are dropped instead of overlapping ours (the gap is padded exactly).
            _ = clock.accept(id)
        }
        clock.markBuffer()
    }

    /// `work`: empty the ring, resample, hand on.
    private func drain() {
        guard let ring else { return }
        let dropped = ring.drain { cycle, mono in
            let out = resample(mono)
            if !out.isEmpty || cycle.first {
                onAudio?(CapturedAudio(samples: out, peak: AudioLevel.peak(mono), hostTime: cycle.hostTime, first: cycle.first))
            }
        }
        if dropped > 0 { NSLog("VoiceType meeting: %@ fell behind, %d audio cycles dropped", work.label, dropped) }
    }

    /// Same streaming conversion as dictation's Recorder: one converter for the whole recording, fed
    /// one buffer at a time, so no samples are lost at buffer edges.
    private func resample(_ mono: [Float]) -> [Float] {
        guard let converter, let sourceFormat else { return mono }
        guard let src = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(mono.count)) else { return [] }
        src.frameLength = AVAudioFrameCount(mono.count)
        mono.withUnsafeBufferPointer { src.floatChannelData![0].update(from: $0.baseAddress!, count: mono.count) }
        let capacity = AVAudioFrameCount(Double(mono.count) * target.sampleRate / sourceFormat.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return [] }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return src
        }
        guard error == nil, out.frameLength > 0, let ch = out.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength)))
    }
}

/// Keeps one capture of a meeting channel going: opens it, switches it when the device or its
/// format changes (the new capture starts before the old one stops, so a failed switch costs
/// nothing), and retries with a backoff when opening fails. Everything runs on `control`; `start`
/// and `stop` never block the caller.
class ChannelCapture {
    var onAudio: ((CapturedAudio) -> Void)?
    /// Opening failed and is being retried (once per failure, until it works again). Main thread.
    var onTrouble: ((String) -> Void)?
    /// Switched to a new capture: the device's name, and whether it follows trouble. Main thread.
    var onSwitched: ((_ device: String, _ afterTrouble: Bool) -> Void)?

    let clock = AudioClock()
    let control: DispatchQueue
    private var running = false
    private var attempt = 0
    private var retry: DispatchWorkItem?
    private var troubled = false
    /// When the last open was attempted, whether it worked or not.
    private var lastAttempt: TimeInterval = 0
    private var recheck: DispatchWorkItem?
    private var recentUnforced: [TimeInterval] = []
    /// Device notifications come in bursts (and opening a device causes some): at most one
    /// unforced attempt every this many seconds, the rest re-checked afterwards.
    static let settle: TimeInterval = 2
    /// More unforced reopens than this in `capWindow` seconds is a loop (a value that never reads
    /// the same twice): further changes wait until the window has passed.
    static let maxUnforced = 3
    static let capWindow: TimeInterval = 60

    init(label: String) { control = DispatchQueue(label: label) }

    /// `done` (main thread) gets nil once audio is flowing, or why it couldn't start.
    func start(_ done: @escaping (Error?) -> Void) {
        control.async {
            self.running = true
            self.lastAttempt = ProcessInfo.processInfo.systemUptime
            do {
                try self.open()
                self.didStart()
                DispatchQueue.main.async { done(nil) }
            } catch {
                self.running = false
                DispatchQueue.main.async { done(error) }
            }
        }
    }

    func stop() {
        control.async {
            self.running = false
            self.retry?.cancel()
            self.retry = nil
            self.recheck?.cancel()
            self.recheck = nil
            self.close()
        }
    }

    /// The watchdog saw no audio since `host`: open again, even on the same device, unless a buffer
    /// came in meanwhile (checked here, on `control`, as a nudge may have waited behind a slow open).
    func nudge(ifNoBufferSince host: UInt64) {
        control.async {
            guard !self.clock.hasBuffer(after: host) else { return }
            self.reopen(force: true, why: "no audio for \(Int(self.clock.secondsSinceAudio)) s")
        }
    }

    // Subclass hooks (on `control`).
    func open() throws { fatalError("override") }
    func close() {}
    func didStart() {}
    /// Why the current capture no longer matches the system's device or format, or nil.
    var staleReason: String? { nil }
    /// The current capture is dropping its audio (see `DeviceCapture.isStale`).
    var dropping: Bool { false }
    var deviceName: String { "" }

    /// A device or format notification (`force` false), or a retry / watchdog nudge (true).
    func reopen(force: Bool, why: String? = nil) {
        guard running else { return }
        let reason: String
        if force {
            reason = why ?? "retry"
        } else {
            guard let stale = staleReason else { return }
            reason = stale
        }
        let now = ProcessInfo.processInfo.systemUptime
        if !force {
            recentUnforced.removeAll { now - $0 > Self.capWindow }
            let sinceLast = now - lastAttempt
            let wait: TimeInterval
            if sinceLast < Self.settle {
                wait = Self.settle - sinceLast
            } else if recentUnforced.count >= Self.maxUnforced {
                // A capture dropping its audio backs off (4, 8, 16, 30 s) rather than waiting out the
                // whole cap: the channel is silent meanwhile.
                let backoff = min(30, Self.settle * pow(2, Double(recentUnforced.count - Self.maxUnforced + 1)))
                wait = dropping ? max(0, backoff - sinceLast) : Self.capWindow - (now - recentUnforced[0])
            } else {
                wait = 0
            }
            if wait > 0 {
                guard recheck == nil else { return }
                if recentUnforced.count >= Self.maxUnforced {
                    NSLog("VoiceType meeting: %@: %d reopens in %d s, waiting %.0f s before the next (%@)", control.label,
                          recentUnforced.count, Int(Self.capWindow), wait, reason)
                }
                let item = DispatchWorkItem { [weak self] in self?.recheck = nil; self?.reopen(force: false) }
                recheck = item
                control.asyncAfter(deadline: .now() + wait, execute: item)
                return
            }
            recentUnforced.append(now)
        }
        NSLog("VoiceType meeting: %@ reopening (%@)", control.label, reason)
        lastAttempt = now
        do {
            try open()
            attempt = 0
            retry?.cancel()
            retry = nil
            let wasTroubled = troubled
            troubled = false
            // A watchdog nudge that worked says nothing here: the watchdog sees the audio come back.
            if !force || wasTroubled {
                let name = deviceName
                DispatchQueue.main.async { self.onSwitched?(name, wasTroubled) }
            }
        } catch {
            NSLog("VoiceType meeting: %@ reopen failed (attempt %d): %@", control.label, attempt + 1, error.localizedDescription)
            attempt += 1
            if !troubled {
                troubled = true
                let why = error.localizedDescription
                DispatchQueue.main.async { self.onTrouble?(why) }
            }
            let item = DispatchWorkItem { [weak self] in self?.reopen(force: true, why: "retry after a failed open") }
            retry?.cancel()
            retry = item
            control.asyncAfter(deadline: .now() + min(8, pow(2, Double(attempt - 1))), execute: item)
        }
    }

    /// Forwards a capture's audio while it is the newest one delivering (see `AudioClock.accept`).
    func forward(_ c: DeviceCapture) {
        let id = c.id, clock = self.clock
        c.onAudio = { [weak self] audio in if clock.accept(id) { self?.onAudio?(audio) } }
        c.onFormatChange = { [weak self] in self?.reopen(force: false) }
    }
}

/// The meeting's microphone: the default input device, followed when it changes (AirPods connect,
/// a headset is unplugged). Separate from dictation's recorder, which keeps working meanwhile.
final class MicCapture: ChannelCapture {
    private var capture: DeviceCapture?
    private var watch: AudioDevices.Watch?

    init() { super.init(label: "meeting-mic-control") }

    override func open() throws {
        guard let device = AudioDevices.defaultInput else { throw CaptureError("No microphone available.") }
        let c = DeviceCapture(device: device, channels: .first, clock: clock, label: "meeting-mic", control: control)
        forward(c)
        try c.start() // the old capture keeps delivering meanwhile; a failed switch leaves it running
        capture?.stop()
        capture = c
    }

    override func didStart() {
        watch = AudioDevices.Watch(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, queue: control) { [weak self] in
            self?.reopen(force: false)
        }
    }

    override func close() {
        watch = nil
        capture?.stop()
        capture = nil
    }

    override var staleReason: String? {
        guard let c = capture else { return "no capture" }
        if let now = AudioDevices.defaultInput, now != c.device {
            return "default input \(AudioDevices.name(c.device) ?? "\(c.device)") → \(AudioDevices.name(now) ?? "\(now)")"
        }
        return c.changeReason ?? (c.isStale ? "its format changed" : nil)
    }

    override var dropping: Bool { capture?.isStale ?? false }

    override var deviceName: String { capture.flatMap { AudioDevices.name($0.device) } ?? "the microphone" }
}

/// The sound of every other app (the people on the call): a Core Audio process tap on all output
/// except VoiceType's own, read through a private aggregate device (macOS 14.4+). macOS asks for
/// "System Audio Recording" the first time. If that is denied the tap simply delivers silence: there
/// is no error and no public API to check first, so the meeting watches for silence instead.
final class SystemAudioCapture: ChannelCapture {
    private struct Tap {
        var tap = AudioObjectID(kAudioObjectUnknown)
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        var capture: DeviceCapture?
        var outputUID: String?
        /// The output device's rate when this was built (AirPods switching profile change it).
        var outputRate: Double?
        var outputRateWatch: AudioDevices.Watch?

        mutating func close() {
            outputRateWatch = nil
            capture?.stop()
            capture = nil
            if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate) }
            if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
            aggregate = AudioObjectID(kAudioObjectUnknown)
            tap = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private var current = Tap()
    private var watch: AudioDevices.Watch?

    init() { super.init(label: "meeting-system-audio-control") }

    override func open() throws {
        let output = AudioDevices.defaultOutput
        let outputUID = output.flatMap(AudioDevices.uid)
        var next: Tap
        do {
            next = try build(clockedBy: outputUID)
        } catch where outputUID != nil {
            // A Multi-Output or aggregate default output may refuse to be nested: tap on its own.
            NSLog("VoiceType meeting: tap with %@ failed (%@), trying without a clock device", outputUID ?? "-", error.localizedDescription)
            next = try build(clockedBy: nil)
        }
        if let output {
            next.outputRate = AudioDevices.sampleRate(output)
            next.outputRateWatch = AudioDevices.Watch(output, kAudioDevicePropertyNominalSampleRate, queue: control) { [weak self] in self?.reopen(force: false) }
        }
        current.close() // only now: a failed rebuild keeps the old tap running
        current = next
    }

    private func build(clockedBy outputUID: String?) throws -> Tap {
        var t = Tap()
        t.outputUID = outputUID
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: AudioDevices.ownProcess.map { [$0] } ?? [])
        description.name = "VoiceType meeting"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var status = AudioHardwareCreateProcessTap(description, &t.tap)
        guard status == noErr else { throw CaptureError("Could not create the system audio tap", status) }

        var config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "VoiceType meeting audio",
            kAudioAggregateDeviceUIDKey: "dev.offline.voicetype.meeting.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            // Not "auto start": that makes AudioDeviceStart wait until some app plays audio (forever,
            // when nothing plays or the permission is off). Started now, the tap delivers silence
            // until there is sound, which is also how a missing permission is noticed.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        if let outputUID {
            config[kAudioAggregateDeviceMainSubDeviceKey] = outputUID
            config[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outputUID]]
        }
        status = AudioHardwareCreateAggregateDevice(config as CFDictionary, &t.aggregate)
        guard status == noErr else {
            t.aggregate = AudioObjectID(kAudioObjectUnknown)
            t.close()
            throw CaptureError("Could not create the meeting audio device", status)
        }
        // The tap's channels: its own format, else whatever its stream (the last one) holds.
        let channels = AudioDevices.get(t.tap, kAudioTapPropertyFormat, AudioStreamBasicDescription()).map { Int($0.mChannelsPerFrame) } ?? 0
        let c = DeviceCapture(device: t.aggregate, channels: .tail(count: channels), clock: clock, label: "meeting-system-audio", control: control)
        forward(c)
        do { try c.start() } catch { // the old tap keeps delivering meanwhile, and stays if this fails
            t.close()
            throw error
        }
        t.capture = c
        return t
    }

    override func didStart() {
        // The aggregate clocks off the output device; when that changes (AirPods connect), rebuild.
        watch = AudioDevices.Watch(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, queue: control) { [weak self] in
            self?.reopen(force: false)
        }
    }

    override func close() {
        watch = nil
        current.close()
    }

    /// A different output device (by UID), a changed output rate, or a changed aggregate.
    override var staleReason: String? {
        guard let c = current.capture else { return "no tap" }
        let uid = AudioDevices.defaultOutput.flatMap(AudioDevices.uid)
        if let was = current.outputUID, let uid, uid != was { return "default output \(was) → \(uid)" }
        // Clocked by the output device: rebuild when its rate changed since (AirPods switching to the
        // headset profile do that). Unknown before or now: not a change.
        if current.outputUID != nil, let was = current.outputRate, let now = AudioDevices.defaultOutput.flatMap(AudioDevices.sampleRate), now != was {
            return "output sample rate \(Int(was)) → \(Int(now)) Hz"
        }
        return c.changeReason ?? (c.isStale ? "its format changed" : nil)
    }

    override var dropping: Bool { current.capture?.isStale ?? false }

    override var deviceName: String { "other apps’ sound" }
}
