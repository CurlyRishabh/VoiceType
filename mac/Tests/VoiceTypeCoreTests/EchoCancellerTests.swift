import Foundation
import Testing
@testable import VoiceTypeCore

@Suite struct EchoCancellerTests {
    /// Noise that comes and goes like syllables, `on` seconds of every 3 (from `from` seconds on).
    func voice(_ seconds: Double, seed: UInt64, from: Double = 0, on: Double = 3, level: Float = 0.1) -> [Float] {
        var state = seed, low: Float = 0
        return (0..<Int(seconds * Double(sampleRate))).map { i in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let noise = Float(Int32(truncatingIfNeeded: state >> 32)) / Float(Int32.max)
            low += 0.4 * (noise - low)
            let t = Double(i) / Double(sampleRate)
            guard t >= from, (t - from).truncatingRemainder(dividingBy: 3) < on else { return 0 }
            return level * low * Float(0.55 + 0.45 * sin(2 * .pi * 4 * t))
        }
    }

    /// More like speech: four resonances, each coming and going in a rhythm of its own.
    func speech(_ seconds: Double, seed: UInt64, on: Double = 3, level: Float = 0.1) -> [Float] {
        var state = seed
        func random() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(Int32(truncatingIfNeeded: state >> 32)) / Double(Int32.max)
        }
        let parts = [(400.0, 2.3), (900, 3.1), (1800, 4.3), (3500, 5.3)].map { (hz: $0.0, rate: $0.1 * (1 + 0.2 * random()), phase: .pi * random()) }
        var y1 = [0.0, 0, 0, 0], y2 = y1
        return (0..<Int(seconds * Double(sampleRate))).map { i in
            let noise = random(), t = Double(i) / Double(sampleRate)
            var sum = 0.0
            for (k, p) in parts.enumerated() {
                let y = noise + 1.9 * cos(2 * .pi * p.hz / Double(sampleRate)) * y1[k] - 0.9025 * y2[k]
                (y2[k], y1[k]) = (y1[k], y)
                sum += y * pow(max(0, sin(2 * .pi * p.rate * t + p.phase)), 2) / 6
            }
            return t.truncatingRemainder(dividingBy: 3) < on ? level * Float(sum) : 0
        }
    }

    /// The loudspeaker heard by the mic: `delay` samples later, through a small room.
    func room(_ s: [Float], delay: Int = 700, gain: Float = 0.3) -> [Float] {
        let taps: [(at: Int, gain: Float)] = [(0, 1), (37, -0.6), (113, 0.45), (260, -0.3), (540, 0.2), (900, 0.1)]
        return s.indices.map { i in
            var v: Float = 0
            for t in taps where i - delay - t.at >= 0 { v += t.gain * s[i - delay - t.at] }
            return gain * v
        }
    }

    /// Cleans `mic` in buffers of `buffer` samples, the others' audio all there already.
    func clean(_ mic: [Float], others: [Float], buffer: Int = 1600, patience: Int? = nil) -> [Float] {
        let c = MicCleaner(patience: patience, available: { others.count }, read: { Array(others[$0.clamped(to: 0..<others.count)]) })
        var out: [Float] = []
        for at in stride(from: 0, to: mic.count, by: buffer) { out += c.feed(Array(mic[at..<min(mic.count, at + buffer)])) }
        return out + c.finish()
    }

    func db(_ s: ArraySlice<Float>) -> Float { 10 * log10(s.reduce(0) { $0 + $1 * $1 } / Float(max(1, s.count)) + 1e-12) }
    func add(_ a: [Float], _ b: [Float]) -> [Float] { zip(a, b).map { $0 + $1 } }

    @Test func theOthersVoicesGo() {
        let others = voice(12, seed: 1), mic = room(others)
        let out = clean(mic, others: others)
        #expect(out.count == mic.count)
        let late = 5 * sampleRate..<12 * sampleRate
        #expect(db(mic[late]) - db(out[late]) > 40)
    }

    /// Me between and over the others' turns: what I said stays, at its place and its level.
    @Test func myVoiceStays() {
        let others = voice(18, seed: 1, on: 2), me = voice(18, seed: 2, from: 7, on: 1.5, level: 0.06)
        let out = clean(add(room(others), me), others: others)
        // 6–8 s the others, 7–8.5 s me, and so on every 3 s: both for 1 s, me alone for half.
        for turn in [7.0, 10, 13, 16] {
            let both = Int((turn + 0.1) * 16000)..<Int((turn + 0.9) * 16000), alone = Int((turn + 1.1) * 16000)..<Int((turn + 1.4) * 16000)
            #expect(abs(db(out[both]) - db(me[both])) < 3, "over the others at \(turn)")
            #expect(abs(db(out[alone]) - db(me[alone])) < 0.5, "alone at \(turn)")
        }
        // Their part before mine is silent.
        #expect(db(out[Int(12.1 * 16000)..<Int(12.7 * 16000)]) < -65)
    }

    /// Loud speakers distort, which no linear filter takes out: the others still go, and my voice over
    /// theirs, as loud as what the mic hears of them, stays. (About 10 dB quieter than that it is lost:
    /// letting it through lets their words back in.)
    @Test func distortedSpeakers() {
        let others = voice(24, seed: 1, on: 2.5, level: 0.4), me = voice(24, seed: 2, from: 10, on: 1.5, level: 0.1)
        let echo = room(others.map { 0.1 * tanh(10 * $0) })
        let out = clean(add(echo, me), others: others)
        for turn in [10.0, 13, 16, 19] {
            let both = Int((turn + 0.1) * 16000)..<Int((turn + 1.4) * 16000)
            #expect(abs(db(out[both]) - db(me[both])) < 2, "at \(turn)")
        }
        let theirs = Int(8.6 * 16000)..<Int(9.9 * 16000)
        #expect(db(echo[theirs]) - db(out[theirs]) > 25)
    }

    /// The others get loud and the speakers distort more than they did so far: that leftover is louder than
    /// the usual one, but it moves from band to band with them, so it is still not me.
    @Test func suddenDistortionIsNotMe() {
        for seed in [UInt64(1), 11, 21] {
            let quiet = speech(24, seed: seed, on: 2.5, level: 0.05), loud = speech(24, seed: seed, on: 2.5, level: 0.2)
            let others = quiet.indices.map { $0 < 12 * sampleRate ? quiet[$0] : loud[$0] }
            let echo = room(others.map { 0.1 * tanh(10 * $0) }), out = clean(echo, others: others)
            for turn in [12.1, 15.1, 18.1, 21.1] {
                let theirs = Int(turn * 16000)..<Int((turn + 2.3) * 16000)
                #expect(db(echo[theirs]) - db(out[theirs]) > 25, "voice \(seed), at \(turn)")
            }
        }
    }

    /// A short "yes" of mine that falls together with a short word of theirs.
    @Test func aShortReplyAtTheSameMomentStays() {
        let whole = voice(20, seed: 1), turns = voice(20, seed: 1, on: 2.5)
        let others = whole.indices.map { $0 < Int(8.5 * 16000) ? turns[$0] : (14 * 16000..<Int(14.5 * 16000)).contains($0) ? whole[$0] : 0 }
        let reply = 14 * 16000..<Int(14.4 * 16000), mine = voice(20, seed: 2, level: 0.08)
        let me = mine.indices.map { reply.contains($0) ? mine[$0] : 0 }
        let out = clean(add(room(others), me), others: others)
        #expect(abs(db(out[reply]) - db(me[reply])) < 1)
    }

    /// Headphones taken off during the call: what I say over the others stays, and they go.
    @Test func headphonesOff() {
        let others = voice(52, seed: 1, on: 2.5), echo = room(others), off = 30 * sampleRate
        let before = voice(52, seed: 2, on: 2.5, level: 0.08), after = voice(52, seed: 2, from: 1, on: 1.5, level: 0.06)
        let me = before.indices.map { $0 < off ? before[$0] : after[$0] }
        let mic = me.indices.map { $0 < off ? me[$0] : me[$0] + echo[$0] }
        let out = clean(mic, others: others)
        for turn in stride(from: 31.0, to: 50, by: 3) {
            let both = Int((turn + 0.1) * 16000)..<Int((turn + 1.4) * 16000)
            #expect(abs(db(out[both]) - db(me[both])) < 2, "at \(turn)")
        }
        for turn in stride(from: 33.0, to: 50, by: 3) {
            let theirs = Int((turn + 0.1) * 16000)..<Int((turn + 0.8) * 16000)
            #expect(db(mic[theirs]) - db(out[theirs]) > 40, "at \(turn)")
        }
    }

    /// Headphones put on during the call: after a few seconds the mic is left as it is.
    @Test func headphonesOn() {
        let others = voice(30, seed: 1), echo = room(others), on = 15 * sampleRate
        let me = voice(30, seed: 2, from: 15, on: 2.8, level: 0.04)
        let out = clean(me.indices.map { $0 < on ? echo[$0] : me[$0] }, others: others)
        let late = 18 * sampleRate..<30 * sampleRate
        #expect(db(me[late]) - db(zip(out, me).map { $0 - $1 }[late]) > 60)
        // Voices more like speech, where the expected echo looks real for a moment now and then.
        let them = speech(30, seed: 101), mine = speech(30, seed: 1, level: 0.04), speakers = room(them)
        let heard = clean(mine.indices.map { $0 < on ? speakers[$0] : mine[$0] }, others: them)
        #expect(db(mine[late]) - db(zip(heard, mine).map { $0 - $1 }[late]) > 60)
    }

    /// Nobody else talking: the recording as it was. On headphones, both talking at once all the time
    /// (the filter looks for an echo that isn't there): hardly touched in the first seconds, then not at all
    /// (`headphonesLeaveTheMicAlone`).
    @Test func nothingToTakeOutChangesNothing() {
        let me = voice(6, seed: 3, on: 2), silence = [Float](repeating: 0, count: me.count)
        for (others, below) in [(silence, Float(60)), ([], 60), (voice(6, seed: 4), 15)] {
            let out = clean(me, others: others)
            #expect(out.count == me.count)
            let off = zip(out, me).map { $0 - $1 }
            #expect(db(me[...]) - db(off[...]) > below)
            #expect(abs(db(me[...]) - db(out[...])) < 1)
        }
    }

    /// On headphones, both talking all the time: after a few seconds the mic is left as it is.
    @Test func headphonesLeaveTheMicAlone() {
        for (me, others) in [(voice(12, seed: 3), voice(12, seed: 4)), (speech(30, seed: 1), speech(30, seed: 101))] {
            let out = clean(me, others: others), late = 7 * sampleRate..<me.count
            #expect(db(me[late]) - db(zip(out, me).map { $0 - $1 }[late]) > 60)
        }
    }

    /// The way from the speakers to the mic changes (the laptop is moved): learned again in a few seconds,
    /// and never louder than the mic meanwhile.
    @Test func followsAChange() {
        let others = voice(16, seed: 5)
        let before = room(others), after = room(others, delay: 900, gain: 0.45)
        let mic = Array(before[..<(8 * sampleRate)] + after[(8 * sampleRate)...])
        let out = clean(mic, others: others)
        #expect(db(out[(8 * sampleRate)..<(9 * sampleRate)]) <= db(mic[(8 * sampleRate)..<(9 * sampleRate)]) + 0.1)
        #expect(db(mic[(11 * sampleRate)...]) - db(out[(11 * sampleRate)...]) > 40)
    }

    /// The sound moves to other speakers, which distort: what is usually left is learned again too.
    @Test func followsAChangeToSpeakersThatDistort() {
        let others = speech(24, seed: 1, on: 2.6)
        let before = room(others), after = room(others.map { 0.08 * tanh(15 * $0) }, delay: 900, gain: 0.35)
        let mic = Array(before[..<(10 * sampleRate)] + after[(10 * sampleRate)...])
        let out = clean(mic, others: others)
        for turn in [15.1, 18.1, 21.1] {
            let theirs = Int(turn * 16000)..<Int((turn + 1.4) * 16000)
            #expect(db(mic[theirs]) - db(out[theirs]) > 40, "at \(turn)")
        }
    }

    @Test func bufferSizesDontMatter() {
        let others = voice(4, seed: 6), mic = add(room(others), voice(4, seed: 7, from: 1, on: 1))
        let whole = clean(mic, others: others, buffer: mic.count)
        #expect(whole.count == mic.count)
        #expect(clean(mic, others: others, buffer: 333) == whole)
        #expect(clean(Array(mic[..<100]), others: others).count == 100)
        #expect(clean([], others: others).isEmpty)
        // A recording picked up after a crash: all there is is there, also when that is nothing.
        #expect(clean(mic, others: others, patience: 0) == whole)
        let alone = clean(mic, others: [], patience: 0)
        #expect(alone.count == mic.count)
        #expect(zip(alone, mic).allSatisfy { abs($0 - $1) < 1e-3 })
    }

    /// Live, the others' audio may stop coming (a device switch): the mic waits half a second, not longer.
    @Test func doesNotWaitForeverForTheOthers() {
        let others = voice(4, seed: 8), me = voice(4, seed: 9)
        var have = 0
        let c = MicCleaner(patience: MicCleaner.patience, available: { have }, read: { Array(others[$0]) })
        var out: [Float] = []
        for at in stride(from: 0, to: me.count, by: 1600) {
            have = min(at + 1600, 2 * sampleRate) // stops after 2 s
            out += c.feed(Array(me[at..<(at + 1600)]))
            let behind = at + 1600 - out.count
            #expect(behind <= MicCleaner.patience + (EchoCanceller.delay + 2) * EchoCanceller.block + 1600)
        }
        #expect((out + c.finish()).count == me.count)
    }
}
