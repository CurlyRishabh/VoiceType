import AVFoundation
import Foundation
import VoiceTypeCore

/// Captures the default input with AVAudioEngine, converts to 16 kHz mono Float32, and runs Silero VAD.
/// Audio is kept in memory only.
final class Recorder {
    struct Captured {
        let samples: [Float]
        let segments: [Segment]?
        let speechDetected: Bool
        var durationMillis: Int { samples.count * 1000 / sampleRate }
        var speechMillis: Int { segments.map { $0.reduce(0) { $0 + $1.length } * 1000 / sampleRate } ?? durationMillis }
    }

    var onLevel: ((Float) -> Void)?
    var onAutoStop: (() -> Void)?
    /// A finished VAD speech segment (main thread). Used to transcribe long dictations while they happen.
    var onSegment: ((Segment) -> Void)?

    private var maxDurationMillis = 5 * 60_000
    private var stopAfterSilenceMillis: Int?

    private let engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "recorder", qos: .userInteractive)
    private var converter: AVAudioConverter?
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1, interleaved: false)!
    private var vad: SherpaVAD?
    private var samples: [Float] = []
    private var segments: [Segment] = []
    private var speechSeen = false
    private var quietSamples = 0
    private var stopped = false
    private var frames = 0

    /// When to stop by itself. `afterSilence`: also once speech is followed by this much silence.
    /// On the audio queue, which reads both while recording.
    func stopsAt(_ maxMillis: Int, afterSilence silenceMillis: Int? = nil) {
        queue.async {
            self.maxDurationMillis = maxMillis
            self.stopAfterSilenceMillis = silenceMillis
        }
    }

    init(vadModel: URL?) {
        vad = vadModel.flatMap(SherpaVAD.init(model:))
    }

    func start() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw EngineError("No microphone available.") }
        converter = AVAudioConverter(from: format, to: target)
        samples.reserveCapacity(sampleRate * 30)
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            self?.convertAndProcess(buffer)
        }
        engine.prepare()
        try engine.start()
    }

    /// Stops capture and returns the audio (blocks briefly to drain the queue).
    func stop() -> Captured {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        return queue.sync {
            stopped = true
            if let vad {
                vad.flush()
                let rest = vad.drain()
                if !rest.isEmpty { speechSeen = true }
                segments += rest
            }
            let c = Captured(samples: samples, segments: vad == nil ? nil : segments,
                             speechDetected: speechSeen || vad == nil)
            samples = []
            return c
        }
    }

    /// Copy of already-captured audio, e.g. to transcribe the first minutes of a hands-free session.
    func snapshot(_ range: Range<Int>) -> [Float] {
        queue.sync {
            let lo = max(0, range.lowerBound), hi = min(samples.count, range.upperBound)
            return hi > lo ? Array(samples[lo..<hi]) : []
        }
    }

    func cancel() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        queue.sync { stopped = true; samples = [] }
    }

    private func convertAndProcess(_ buffer: AVAudioPCMBuffer) {
        guard let converter else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, out.frameLength > 0, let ch = out.floatChannelData else { return }
        let chunk = Array(UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength)))
        queue.async { self.process(chunk) }
    }

    private func process(_ chunk: [Float]) {
        if stopped { return }
        samples.append(contentsOf: chunk)

        frames += 1
        if frames % 2 == 0, let onLevel {
            let level = AudioLevel.meter(AudioLevel.rms(chunk))
            DispatchQueue.main.async { onLevel(level) }
        }

        if let vad {
            vad.accept(chunk)
            if vad.isSpeech { speechSeen = true; quietSamples = 0 } else if speechSeen { quietSamples += chunk.count }
            let finished = vad.drain()
            segments += finished
            if !finished.isEmpty, let cb = onSegment {
                DispatchQueue.main.async { finished.forEach(cb) }
            }
        }
        let paused = stopAfterSilenceMillis.map { quietSamples * 1000 / sampleRate >= $0 } ?? false
        if paused || samples.count * 1000 / sampleRate >= maxDurationMillis {
            stopped = true
            let cb = onAutoStop
            DispatchQueue.main.async { cb?() }
        }
    }
}
