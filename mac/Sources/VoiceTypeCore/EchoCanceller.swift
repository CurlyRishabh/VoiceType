import Accelerate
import Foundation

// Taking the others' voices out of your microphone. On a call without headphones the mic hears the
// speakers, and the transcript gave their words to "Me". What the speakers played is known exactly
// (system.wav), so it is subtracted, as call apps do for the far end:
//
// 1. a linear filter learns the way from the speakers to the mic (a partitioned-block
//    frequency-domain Kalman filter: it needs no "who is talking" switch) and subtracts it;
// 2. what is left while the others talk is muted, unless it is louder than the leftover echo has
//    been, band by band, and does not move from band to band as the echo does: that is you, also
//    when someone louder talks over you;
// 3. what is left of the echo under your voice is turned down.
//
// On headphones the echo the filter expects is not in the mic: the mic is then left as it is, and
// nothing about the echo is learned from it. Headphones may come and go during a call.
//
// Measured on a 19-minute Teams call on laptop speakers: words of the others under "Me" 91 → 8,
// your own words 956 → 981. Of 180 words said over someone louder, 104 are kept (2 without any of
// this, 37 without step 2's bands). Turning the leftover down by 20 dB in place of muting it keeps
// 141, and puts 280 more words of the others under "Me".

/// One block of microphone and of the others' audio at a time. Not thread-safe.
public final class EchoCanceller {
    /// Samples per block (32 ms).
    public static let block = 512
    /// The others' audio is read this far ahead of the mic (64 ms): the two recordings' clocks may be
    /// off by a little either way, and the filter can only look back.
    public static let lead = 1024
    /// Blocks between a block going in and its cleaned audio coming out: whether you were talking is
    /// decided with a little of what follows.
    public static let delay = around + minRun - 1 + hang + 1

    /// Filter length in blocks: 256 ms, 64 of them the lead.
    static let taps = 8
    /// How much the filter forgets per block (the way from the speakers to the mic changes slowly).
    static let keepRate = 0.9995
    static let bands = 18
    /// How far (dB, averaged over the bands) the leftover must be above the usual echo to be you.
    static let voiceMargin = 8.0
    /// The margin is averaged over this many blocks each side, must hold for `minRun`, and opens the
    /// mic `hang` blocks before and after.
    static let half = 4, minRun = 4, hang = 5
    /// A leftover of the others moves from band to band as they do; your voice doesn't. How alike the two
    /// are (`likeness`, over `around` blocks each side, about half a second) tells a loud leftover from you.
    /// On three Teams calls, short replies put where the others start to talk are kept 79 % of the time (86 %
    /// without this), and the others' own start is taken for you 1 % of the time (19 % without).
    static let around = 8
    static let alike = 0.6
    /// How much of the echo the filter expects is really in the mic, averaged over about 1.5 s: all of it
    /// (0.96 and up for 99 % of the time, on the same calls) from the speakers, also while you talk; on
    /// headphones none (0, give or take 0.6). Below this, or above it for less than `minRun` blocks (too
    /// short to be told from you, so it would only cut into your words), the mic is left alone.
    static let present = 0.8, presentRate = 0.02
    /// Blocks of echo until the filter knows the way from the speakers (about 5 s).
    static let settling = 150
    /// Echo quieter than this (dB of band power) is not heard: nothing to mute.
    static let echoFloor = -35.0
    static let suppression = 2.0, suppressionFloor = 0.1

    private static let n = block, size = 2 * block, bins = block + 1
    private let fft = RealFFT(log2n: 10)

    // The linear filter. Spectra are `bins` long; `taps` of them in a row, newest first for `h`, a
    // ring for `x` (`newest` is its first).
    private var xr, xi, x2, hr, hi, c: [Double]
    private var newest = 0
    private var noise = [Double](repeating: 1e-2, count: bins)
    private var oldReference = [Double](repeating: 0, count: n)
    /// The echo the filter expects, and how much of it was found in the mic (running means, as power).
    private var expected = 0.0, found = 0.0
    /// Blocks in a row in which enough of it was found.
    private var present = 0
    /// Blocks the filter made worse lately, less those it didn't.
    private var worse = 0

    // The leftover-echo detector and suppressor.
    private var lastError = [Double](repeating: 0, count: n), lastEcho = [Double](repeating: 0, count: n)
    private var errorBands = [Double](repeating: 0, count: bands), echoBands = [Double](repeating: 0, count: bands)
    /// How much of the subtracted echo is usually left, per band (dB): a running low quantile.
    private var leak = [Double](repeating: -12, count: bands)
    private var echoBlocks = 0
    private var smoothError = [Double](repeating: 0, count: bins), smoothEcho = [Double](repeating: 0, count: bins)
    private var overlap = [Double](repeating: 0, count: n)
    private let hann: [Double], sine: [Double]
    private let edges: [Int]
    /// Per bin: the band centre at or below it, and how far it is towards the next.
    private let between: [(band: Int, part: Double)]

    // Decisions wait for the blocks after them: rings, by block number.
    private static let ring = 32
    private var margin = [Double](repeating: 0, count: ring)
    /// Band levels (dB) of the leftover and of the echo.
    private var leftLevels = [[Double]](repeating: [Double](repeating: 0, count: bands), count: ring)
    private var echoLevels = [[Double]](repeating: [Double](repeating: 0, count: bands), count: ring)
    private var hasEcho = [Bool](repeating: false, count: ring), voice = [Bool](repeating: false, count: ring)
    private var cleaned = [[Float]](repeating: [], count: ring)
    private var count = 0, run = 0

    public init() {
        let all = Self.taps * Self.bins
        xr = [Double](repeating: 0, count: all)
        xi = xr; x2 = xr; hr = xr; hi = xr
        c = [Double](repeating: 1, count: all)
        let m = Self.size
        hann = (0..<m).map { 0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(m - 1)) }
        sine = (0..<m).map { sin(.pi * (Double($0) + 0.5) / Double(m)) }
        // 200 Hz to 6 kHz, evenly on a log scale.
        let hz = Double(sampleRate) / Double(m)
        let e = (0...Self.bands).map { Int((200 * pow(30, Double($0) / Double(Self.bands)) / hz).rounded()) }
        edges = e
        let centre = (0..<Self.bands).map { Double(e[$0] + e[$0 + 1]) / 2 }
        between = (0..<Self.bins).map { bin in
            let b = Double(bin)
            guard let above = centre.firstIndex(where: { $0 > b }) else { return (Self.bands - 1, 0) }
            return above == 0 ? (0, 0) : (above - 1, (b - centre[above - 1]) / (centre[above] - centre[above - 1]))
        }
    }

    /// `mic`: a block of the microphone; `reference`: the others' audio from `lead` samples later.
    /// Returns the cleaned block that went in `delay` blocks ago (nil until there is one).
    public func process(mic: [Float], reference: [Float]) -> [Float]? {
        let mic = mic.map { $0.isFinite ? Double($0) : 0 }
        var (error, echo) = subtract(mic, reference.map { $0.isFinite ? Double($0) : 0 })
        // A filter that adds more than it takes away (the laptop was moved, the output changed) is worse
        // than none: the mic as it is, and when that goes on for half a second, learn afresh.
        let power = mic.reduce(0) { $0 + $1 * $1 }, left = error.reduce(0) { $0 + $1 * $1 }
        // The expected echo counts at most as loud as the mic: speakers can't follow a sudden loud moment.
        let heard = echo.reduce(0) { $0 + $1 * $1 }, scale = heard > power ? (power / heard).squareRoot() : 1
        expected += Self.presentRate * (scale * scale * heard - expected)
        found += Self.presentRate * (scale * zip(mic, echo).reduce(0) { $0 + $1.0 * $1.1 } - found)
        present = found > Self.present * expected ? present + 1 : 0
        let speakers = present >= Self.minRun, asItIs = left > power || !speakers
        if asItIs { error = mic }
        worse = left > 1.1 * power ? worse + 1 : max(0, worse - 1)
        if worse >= 16 { forget() }
        let t = count
        count += 1
        measure(error, echo, t, speakers: speakers, learn: !asItIs)
        // The blocks around it settle block `t - around`; a run of `minRun` is a voice.
        let j = t - Self.around
        if j >= 0 {
            var sum = 0.0
            for k in max(0, j - Self.half)...(j + Self.half) { sum += margin[k % Self.ring] }
            if sum / Double(2 * Self.half + 1) > Self.voiceMargin, hasEcho[j % Self.ring], likeness(max(0, j - Self.around)...t) < Self.alike {
                run += 1
                if run >= Self.minRun { for k in (run == Self.minRun ? j - Self.minRun + 1 : j)...j { voice[k % Self.ring] = true } }
            } else {
                run = 0
            }
        }
        let out = t - Self.delay
        return out >= 0 ? gated(out) : nil
    }

    /// How far the leftover follows the echo over these blocks: 1 = in step in every band, 0 = not at all.
    private func likeness(_ blocks: ClosedRange<Int>) -> Double {
        let bands = Self.bands
        let heard = blocks.map { $0 % Self.ring }.filter { echoLevels[$0][2..<14].reduce(0, +) / 12 > Self.echoFloor - 10 }
        guard heard.count >= Self.minRun else { return 0 }
        func moves(_ levels: [[Double]]) -> [Double] {
            var s = heard.flatMap { levels[$0] }
            for b in 0..<bands {
                let mean = stride(from: b, to: s.count, by: bands).reduce(0) { $0 + s[$1] } / Double(heard.count)
                for i in stride(from: b, to: s.count, by: bands) { s[i] -= mean }
            }
            // All bands louder at once says little: so they are when you and the others start together. But
            // until the filter knows the way, the echo is still there as it was, and that is what tells it.
            guard echoBlocks >= Self.settling else { return s }
            for t in stride(from: 0, to: s.count, by: bands) {
                let mean = s[t..<(t + bands)].reduce(0, +) / Double(bands)
                for i in t..<(t + bands) { s[i] -= mean }
            }
            return s
        }
        func product(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }
        let left = moves(leftLevels), echo = moves(echoLevels)
        return product(left, echo) / max((product(left, left) * product(echo, echo)).squareRoot(), 1e-9)
    }

    // MARK: 1. the linear filter

    /// The mic without the echo the filter expects, and that echo.
    private func subtract(_ mic: [Double], _ reference: [Double]) -> (error: [Double], echo: [Double]) {
        let n = Self.n, bins = Self.bins, taps = Self.taps
        var time = oldReference + reference
        oldReference = reference
        newest = (newest + taps - 1) % taps
        let at = newest * bins
        var re = [Double](repeating: 0, count: bins), im = re
        fft.forward(time, &re, &im)
        for k in 0..<bins { xr[at + k] = re[k]; xi[at + k] = im[k]; x2[at + k] = re[k] * re[k] + im[k] * im[k] }

        var yr = [Double](repeating: 0, count: bins), yi = yr
        for p in 0..<taps {
            let x = ((newest + p) % taps) * bins, h = p * bins
            for k in 0..<bins {
                yr[k] += xr[x + k] * hr[h + k] - xi[x + k] * hi[h + k]
                yi[k] += xr[x + k] * hi[h + k] + xi[x + k] * hr[h + k]
            }
        }
        fft.inverse(yr, yi, &time)
        let echo = Array(time[n...])
        var error = mic
        for i in 0..<n { error[i] -= echo[i] }

        for i in 0..<n { time[i] = 0; time[n + i] = error[i] }
        fft.forward(time, &re, &im)
        var total = [Double](repeating: 0, count: bins)
        for p in 0..<taps {
            let x = ((newest + p) % taps) * bins, h = p * bins
            for k in 0..<bins { total[k] += c[h + k] * x2[x + k] }
        }
        for k in 0..<bins {
            noise[k] = 0.8 * noise[k] + 0.2 * (re[k] * re[k] + im[k] * im[k])
            total[k] = 0.5 * total[k] + noise[k] + 1e-8
        }
        let a2 = Self.keepRate * Self.keepRate
        var gr = yr, gi = yi
        for p in 0..<taps {
            let x = ((newest + p) % taps) * bins, h = p * bins
            for k in 0..<bins {
                let mu = c[h + k] / total[k]
                c[h + k] = a2 * max(1 - 0.5 * mu * x2[x + k], 0) * c[h + k] + (1 - a2) * (hr[h + k] * hr[h + k] + hi[h + k] * hi[h + k]) + 1e-9
                gr[k] = mu * (xr[x + k] * re[k] + xi[x + k] * im[k])
                gi[k] = mu * (xr[x + k] * im[k] - xi[x + k] * re[k])
            }
            // Only the first half of the correction is a real filter: the rest is wrap-around.
            fft.inverse(gr, gi, &time)
            for i in n..<(2 * n) { time[i] = 0 }
            fft.forward(time, &gr, &gi)
            for k in 0..<bins {
                hr[h + k] = Self.keepRate * (hr[h + k] + gr[k])
                hi[h + k] = Self.keepRate * (hi[h + k] + gi[k])
            }
        }
        return (error, echo)
    }

    /// As at the start: another way from the speakers also leaves other echo.
    private func forget() {
        for i in hr.indices { hr[i] = 0; hi[i] = 0; c[i] = 1 }
        worse = 0
        expected = 0
        found = 0
        leak = [Double](repeating: -12, count: Self.bands)
        echoBlocks = 0
    }

    // MARK: 2. and 3. what the filter leaves

    /// Block `t`: how far the leftover is above the usual echo, and the audio with the rest of the echo turned down.
    /// `learn`: the filter's echo was taken out of `error`, so it shows what is usually left.
    private func measure(_ error: [Double], _ echo: [Double], _ t: Int, speakers: Bool, learn: Bool) {
        let n = Self.n, bins = Self.bins, slot = t % Self.ring
        let e = lastError + error, y = lastEcho + echo
        lastError = error
        lastEcho = echo
        func power(_ s: [Double]) -> [Double] {
            var re = [Double](repeating: 0, count: bins), im = re
            fft.forward(zip(s, hann).map { $0 * $1 }, &re, &im)
            return zip(re, im).map { $0 * $0 + $1 * $1 }
        }
        let pe = power(e), py = power(y)
        for b in 0..<Self.bands {
            let r = edges[b]..<max(edges[b + 1], edges[b] + 1), width = Double(r.count)
            let left = pe[r].reduce(0, +) / width, heard = py[r].reduce(0, +) / width
            leftLevels[slot][b] = 10 * log10(left + 1e-7)
            echoLevels[slot][b] = 10 * log10(heard + 1e-7)
            errorBands[b] = 0.5 * errorBands[b] + 0.5 * left
            echoBands[b] = max(0.5 * echoBands[b] + 0.5 * heard, 0.6 * echoBands[b])
        }
        let echoing = 10 * log10(echoBands[2..<14].reduce(0, +) / 12 + 1e-10) > Self.echoFloor
        if echoing && learn { echoBlocks += 1 }
        var sum = 0.0
        for b in 0..<Self.bands {
            let ratio = 10 * log10(errorBands[b] + 1e-10) - 10 * log10(echoBands[b] + 1e-10)
            // Quick for the first seconds of echo, then slow: it must not follow your voice.
            if echoing && learn { leak[b] += (echoBlocks < Self.settling ? 0.25 : 0.03) * (0.35 - (ratio < leak[b] ? 1 : 0)) }
            sum += min(max(ratio - leak[b], -5), 20)
        }
        margin[slot] = sum / Double(Self.bands)
        hasEcho[slot] = echoing && speakers
        voice[slot] = false

        var re = [Double](repeating: 0, count: bins), im = re
        fft.forward(zip(e, sine).map { $0 * $1 }, &re, &im)
        for k in 0..<bins {
            smoothError[k] = 0.5 * smoothError[k] + 0.5 * pe[k]
            smoothEcho[k] = max(0.5 * smoothEcho[k] + 0.5 * py[k], 0.6 * smoothEcho[k])
            guard echoing && speakers else { continue }
            let (b, part) = between[k]
            let usual = pow(10, (part == 0 ? leak[b] : leak[b] + part * (leak[b + 1] - leak[b])) / 10)
            let gain = max(1 - Self.suppression * usual * smoothEcho[k] / (smoothError[k] + 1e-12), Self.suppressionFloor)
            re[k] *= gain
            im[k] *= gain
        }
        var time = [Double](repeating: 0, count: 2 * n)
        fft.inverse(re, im, &time)
        // Overlap-add: this block finishes the one before it.
        if t > 0 { cleaned[(t - 1) % Self.ring] = (0..<n).map { Float(overlap[$0] + time[$0] * sine[$0]) } }
        for i in 0..<n { overlap[i] = time[n + i] * sine[n + i] }
    }

    /// Block `t` with the mic open or muted, 10 ms from one to the other.
    private func gated(_ t: Int) -> [Float] {
        func open(_ t: Int) -> Float {
            guard t >= 0, hasEcho[t % Self.ring] else { return 1 }
            return (max(0, t - Self.hang)...(t + Self.hang)).contains { voice[$0 % Self.ring] } ? 1 : 0
        }
        var out = cleaned[t % Self.ring]
        let before = open(t - 1), now = open(t), after = open(t + 1), ramp = sampleRate / 200
        guard before != 1 || now != 1 || after != 1 else { return out }
        for i in 0..<Self.n {
            var g = now
            if i < ramp { g += (before - now) * Float(ramp - i) / Float(2 * ramp) }
            if i > Self.n - ramp { g += (after - now) * Float(i - (Self.n - ramp)) / Float(2 * ramp) }
            out[i] *= g
        }
        return out
    }
}

/// The microphone channel cleaned as it is recorded: buffers of any size in, the same samples out
/// (same positions, about half a second later), with the others' audio read back from its recording.
public final class MicCleaner {
    /// Live: the mic waits this long for the others' audio, then goes on without it (no permission
    /// for system audio, a device being switched).
    public static let patience = sampleRate / 2

    private let canceller = EchoCanceller()
    private let available: () -> Int
    private let read: (Range<Int>) -> [Float]
    private let patience: Int?
    private var waiting: [Float] = []
    private var fed = 0, processed = 0, given = 0

    /// `available`: samples of the others recorded so far; `read`: those samples. `patience` nil: wait
    /// for them until `finish` (audio already recorded).
    public init(patience: Int?, available: @escaping () -> Int, read: @escaping (Range<Int>) -> [Float]) {
        self.patience = patience
        self.available = available
        self.read = read
    }

    public func feed(_ samples: [Float]) -> [Float] {
        waiting += samples
        fed += samples.count
        return drain(all: false)
    }

    /// The rest. The others' recording must be complete.
    public func finish() -> [Float] {
        let n = EchoCanceller.block, left = fed - given
        // Silence pushes the last real samples through the canceller.
        waiting += [Float](repeating: 0, count: (n - fed % n) % n + EchoCanceller.delay * n)
        return Array(drain(all: true).prefix(left))
    }

    private func drain(all: Bool) -> [Float] {
        let n = EchoCanceller.block
        var out: [Float] = [], used = 0
        var have = available()
        while waiting.count - used >= n {
            let from = processed + EchoCanceller.lead, to = from + n
            if have < to { have = available() }
            guard all || have >= to || patience.map({ waiting.count - used >= $0 + n }) ?? false else { break }
            var reference = have > from ? read(from..<min(to, have)) : []
            reference += [Float](repeating: 0, count: n - reference.count)
            if let clean = canceller.process(mic: Array(waiting[used..<(used + n)]), reference: reference) { out += clean }
            used += n
            processed += n
        }
        waiting.removeFirst(used)
        given += out.count
        return out
    }
}

/// A real FFT of 2^log2n samples with plain (unpacked) half spectra, scaled as numpy's rfft / irfft.
final class RealFFT {
    private let log2n: vDSP_Length, n: Int
    private let setup: FFTSetupD
    private var pr: [Double], pi: [Double]

    init(log2n: Int) {
        self.log2n = vDSP_Length(log2n)
        n = 1 << log2n
        setup = vDSP_create_fftsetupD(vDSP_Length(log2n), FFTRadix(kFFTRadix2))!
        pr = [Double](repeating: 0, count: n / 2)
        pi = pr
    }

    deinit { vDSP_destroy_fftsetupD(setup) }

    func forward(_ x: [Double], _ re: inout [Double], _ im: inout [Double]) {
        let h = n / 2
        pr.withUnsafeMutableBufferPointer { r in
            pi.withUnsafeMutableBufferPointer { i in
                var s = DSPDoubleSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                x.withUnsafeBytes { vDSP_ctozD($0.bindMemory(to: DSPDoubleComplex.self).baseAddress!, 2, &s, 1, vDSP_Length(h)) }
                vDSP_fft_zripD(setup, &s, 1, log2n, FFTDirection(kFFTDirection_Forward))
                for k in 1..<h { re[k] = r[k] / 2; im[k] = i[k] / 2 } // vDSP's forward transform is twice the DFT
                re[0] = r[0] / 2; im[0] = 0 // packed: the last bin sits in the first one's imaginary part
                re[h] = i[0] / 2; im[h] = 0
            }
        }
    }

    func inverse(_ re: [Double], _ im: [Double], _ x: inout [Double]) {
        let h = n / 2, scale = 1 / Double(n)
        pr.withUnsafeMutableBufferPointer { r in
            pi.withUnsafeMutableBufferPointer { i in
                for k in 1..<h { r[k] = re[k] * scale; i[k] = im[k] * scale }
                r[0] = re[0] * scale
                i[0] = re[h] * scale
                var s = DSPDoubleSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft_zripD(setup, &s, 1, log2n, FFTDirection(kFFTDirection_Inverse))
                x.withUnsafeMutableBytes { vDSP_ztocD(&s, 1, $0.bindMemory(to: DSPDoubleComplex.self).baseAddress!, 2, vDSP_Length(h)) }
            }
        }
    }
}
