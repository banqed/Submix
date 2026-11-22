import Foundation
import Accelerate

// MARK: - Settings

/// One strip's effects, in the units the editor shows. The chain order is fixed:
/// gate, EQ, compressor, voice, delay, reverb, then the ducker.
struct FX: Codable, Equatable {
    var gateOn = false
    var gateThreshold: Float = -45      // dB
    var gateRelease: Float = 200        // ms

    var eqOn = false
    var lowCut: Float = 20              // Hz, 20 is off
    var low: Float = 0                  // dB, shelf at 120 Hz
    var mid: Float = 0                  // dB
    var midFreq: Float = 1000           // Hz
    var high: Float = 0                 // dB, shelf at 6 kHz

    var compOn = false
    var compThreshold: Float = -20      // dB
    var ratio: Float = 4
    var attack: Float = 10              // ms
    var release: Float = 150            // ms
    var makeup: Float = 0               // dB

    var duckOn = false
    var duckSource = ""                 // channel ID that pushes this one down
    var duckThreshold: Float = -40      // dB
    var duckAmount: Float = -12         // dB
    var duckRelease: Float = 500        // ms

    var voiceOn = false
    var pitch: Float = 0                // semitones
    var robot: Float = 0                // %

    var delayOn = false
    var delayTime: Float = 250          // ms
    var feedback: Float = 35            // %
    var delayMix: Float = 30            // %

    var reverbOn = false
    var size: Float = 50                // %
    var damping: Float = 50             // %
    var reverbMix: Float = 25           // %

    var anyOn: Bool { gateOn || eqOn || compOn || duckOn || voiceOn || delayOn || reverbOn }

    static let voicePresets: [(name: String, pitch: Float, robot: Float)] = [
        ("Deep", -4, 0), ("Monster", -8, 20), ("Chipmunk", 7, 0), ("Helium", 12, 0), ("Robot", 0, 100),
    ]

    /// The same settings in the units the audio callback works in.
    func params(duckSlot: Int, isTrigger: Bool) -> FXParams {
        func lin(_ db: Float) -> Float { pow(10, db / 20) }
        var p = FXParams()
        p.gateOn = gateOn; p.eqOn = eqOn; p.compOn = compOn; p.voiceOn = voiceOn
        p.delayOn = delayOn; p.reverbOn = reverbOn
        p.duckOn = duckOn && duckSlot >= 0
        p.isTrigger = isTrigger
        p.active = p.gateOn || p.eqOn || p.compOn || p.duckOn || p.voiceOn || p.delayOn || p.reverbOn || isTrigger
        p.gateThreshold = lin(gateThreshold); p.gateRelease = gateRelease / 1000
        p.lowCut = lowCut; p.low = low; p.mid = mid; p.midFreq = midFreq; p.high = high
        p.compThreshold = compThreshold; p.ratio = max(1, ratio); p.attack = attack / 1000
        p.release = release / 1000; p.makeup = lin(makeup)
        p.duckSlot = Int32(duckSlot); p.duckThreshold = lin(duckThreshold); p.duckGain = lin(duckAmount)
        p.duckRelease = duckRelease / 1000
        p.pitch = pitch; p.robot = robot / 100
        p.delayTime = delayTime / 1000; p.feedback = min(0.95, feedback / 100); p.delayMix = delayMix / 100
        p.size = size / 100; p.damping = damping / 100; p.reverbMix = reverbMix / 100
        return p
    }
}

/// Plain numbers only, so the callback can read it without touching reference counts.
struct FXParams: Equatable {
    var gateOn = false, eqOn = false, compOn = false, duckOn = false, voiceOn = false, delayOn = false, reverbOn = false
    var isTrigger = false               // another strip ducks from this one, so its level is tracked
    var active = false                  // anything at all to do
    var gateThreshold: Float = 0, gateRelease: Float = 0.2
    var lowCut: Float = 20, low: Float = 0, mid: Float = 0, midFreq: Float = 1000, high: Float = 0
    var compThreshold: Float = -20, ratio: Float = 4, attack: Float = 0.01, release: Float = 0.15, makeup: Float = 1
    var duckSlot: Int32 = -1, duckThreshold: Float = 0.01, duckGain: Float = 0.25, duckRelease: Float = 0.5
    var pitch: Float = 0, robot: Float = 0
    var delayTime: Float = 0.25, feedback: Float = 0.35, delayMix: Float = 0.3
    var size: Float = 0.5, damping: Float = 0.5, reverbMix: Float = 0.25
}

// MARK: - Per-slot state

/// One slot's effect settings and running state. The main thread writes `p`, `version` and
/// `reset` and hands over buffers; everything else belongs to the audio callback.
struct SlotFX {
    var p = FXParams()
    var version: UInt32 = 0
    var reset = false

    var seen: UInt32 = .max
    var rate: Float = 0
    var level: Float = 0, levelPrev: Float = 0          // peak after the compressor, this cycle and last

    var gateGain: Float = 0, gateHold: Int32 = 0, gateHoldLen: Int32 = 0, gateAttack: Float = 0, gateRel: Float = 0
    var eqBands: Int32 = 0                               // bit per filter in use
    var compGR: Float = 0, compAtk: Float = 0, compRel: Float = 0, grPeak: Float = 0
    var duckNow: Float = 1, duckHold: Int32 = 0, duckAtk: Float = 0, duckRel: Float = 0
    var voicePhase: Float = 0, voiceWrite: Int32 = 0, voiceWindow: Float = 0, voiceInc: Float = 0
    var ringPhase: Float = 0, ringInc: Float = 0
    var delayWrite: Int32 = 0, delayNow: Float = 0
    var wasVoice = false, wasDelay = false, wasReverb = false

    let coef: UnsafeMutablePointer<Float>               // filter coefficients and small states
    let lines: UnsafeMutablePointer<Int32>              // reverb delay lines: offset, length, position
    var voiceBuf: UnsafeMutablePointer<Float>?
    var delayBuf: UnsafeMutablePointer<Float>?
    var reverbBuf: UnsafeMutablePointer<Float>?

    init() {
        coef = .allocate(capacity: Effects.coefCount)
        coef.initialize(repeating: 0, count: Effects.coefCount)
        lines = .allocate(capacity: Effects.lineCount * 3)
        lines.initialize(repeating: 0, count: Effects.lineCount * 3)
    }
}

// MARK: - DSP

/// The effects themselves. Everything here runs in the audio callback: no allocation, no locks,
/// no Swift arrays.
enum Effects {
    static let voiceLen = 16384                 // per channel, a power of two
    static let delayCap = 192_000               // per channel: one second at up to 192 kHz
    static let lineCount = 24                   // reverb: (8 combs + 4 allpasses) × 2 channels
    private static let eqCoef = 0               // 4 filters × 5 coefficients
    private static let eqState = 20             // 4 filters × (left z1 z2, right z1 z2)
    private static let combLP = 36              // 16 comb damping states
    static let coefCount = 52

    // Freeverb's delay lengths at 44.1 kHz. The right channel's are 23 samples longer.
    @inline(__always) private static func lineLength(_ k: Int) -> Int {
        switch k {
        case 0: return 1116
        case 1: return 1188
        case 2: return 1277
        case 3: return 1356
        case 4: return 1422
        case 5: return 1491
        case 6: return 1557
        case 7: return 1617
        case 8: return 556
        case 9: return 441
        case 10: return 341
        default: return 225
        }
    }
    @inline(__always) private static func lineCapacity(_ k: Int) -> Int { Int(Float(lineLength(k) + 23) * 4.4) + 4 }
    static let reverbCapacity: Int = 2 * (0..<12).reduce(0) { $0 + lineCapacity($1) }

    /// Makes sure the buffers an enabled effect needs exist. Main thread only.
    static func allocate(_ f: UnsafeMutablePointer<SlotFX>, for p: FXParams) {
        func zeroed(_ n: Int) -> UnsafeMutablePointer<Float> {
            let b = UnsafeMutablePointer<Float>.allocate(capacity: n)
            b.initialize(repeating: 0, count: n)
            return b
        }
        if p.voiceOn, f.pointee.voiceBuf == nil { f.pointee.voiceBuf = zeroed(voiceLen * 2) }
        if p.delayOn, f.pointee.delayBuf == nil { f.pointee.delayBuf = zeroed(delayCap * 2) }
        if p.reverbOn, f.pointee.reverbBuf == nil { f.pointee.reverbBuf = zeroed(reverbCapacity) }
    }

    /// Runs one slot's chain over a stereo buffer in place.
    static func process(_ f: UnsafeMutablePointer<SlotFX>, _ all: UnsafeMutablePointer<SlotFX>, _ slotCount: Int,
                        _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ n: Int,
                        _ rate: Float) {
        if f.pointee.seen != f.pointee.version || f.pointee.rate != rate || f.pointee.reset { configure(f, rate) }
        let p = f.pointee.p
        if p.gateOn { gate(f, p, left, right, n) }
        if p.eqOn, f.pointee.eqBands != 0 { equalise(f, left, right, n) }
        if p.compOn { compress(f, p, left, right, n) }
        if p.isTrigger {
            var a: Float = 0, b: Float = 0
            vDSP_maxmgv(left, 1, &a, vDSP_Length(n))
            vDSP_maxmgv(right, 1, &b, vDSP_Length(n))
            f.pointee.level = max(f.pointee.level, max(a, b))
        }
        if p.voiceOn, let buf = f.pointee.voiceBuf { voice(f, p, buf, left, right, n) }
        if p.delayOn, let buf = f.pointee.delayBuf { delay(f, p, buf, left, right, n, rate) }
        if p.reverbOn, let buf = f.pointee.reverbBuf { reverb(f, p, buf, left, right, n) }
        if p.duckOn, p.duckSlot >= 0, Int(p.duckSlot) < slotCount {
            let t = all + Int(p.duckSlot)
            duck(f, p, max(t.pointee.level, t.pointee.levelPrev), left, right, n, rate)
        }
    }

    /// Called once per cycle before any slot is processed, so a level left by a source that
    /// has stopped fades from the ducker's view.
    @inline(__always) static func beginCycle(_ all: UnsafeMutablePointer<SlotFX>, _ slotCount: Int) {
        for s in 0..<slotCount {
            all[s].levelPrev = all[s].level
            all[s].level = 0
        }
    }

    // MARK: Turning settings into coefficients

    private static func configure(_ f: UnsafeMutablePointer<SlotFX>, _ rate: Float) {
        let version = f.pointee.version
        let p = f.pointee.p
        let fresh = f.pointee.reset || f.pointee.rate != rate
        func smooth(_ seconds: Float) -> Float { 1 - exp(-1 / (max(0.0005, seconds) * rate)) }

        f.pointee.gateAttack = smooth(0.002)
        f.pointee.gateRel = smooth(p.gateRelease)
        f.pointee.gateHoldLen = Int32(0.08 * rate)

        let c = f.pointee.coef
        var bands: Int32 = 0
        if p.lowCut > 20.5 { highPass(c + eqCoef, p.lowCut, rate); bands |= 1 }
        if abs(p.low) > 0.05 { shelf(c + eqCoef + 5, 120, p.low, rate, high: false); bands |= 2 }
        if abs(p.mid) > 0.05 { peak(c + eqCoef + 10, p.midFreq, p.mid, rate); bands |= 4 }
        if abs(p.high) > 0.05 { shelf(c + eqCoef + 15, 6000, p.high, rate, high: true); bands |= 8 }
        f.pointee.eqBands = bands

        f.pointee.compAtk = exp(-1 / (max(0.0001, p.attack) * rate))
        f.pointee.compRel = exp(-1 / (max(0.005, p.release) * rate))
        f.pointee.duckAtk = smooth(0.03)
        f.pointee.duckRel = smooth(p.duckRelease)

        let window = min(Float(voiceLen - 4), 0.045 * rate)
        f.pointee.voiceWindow = window
        f.pointee.voiceInc = (1 - pow(2, p.pitch / 12)) / window
        f.pointee.ringInc = 2 * .pi * 70 / rate

        if p.voiceOn, fresh || !f.pointee.wasVoice, let b = f.pointee.voiceBuf {
            memset(b, 0, voiceLen * 2 * 4)
            f.pointee.voicePhase = 0
            f.pointee.voiceWrite = 0
        }
        if p.delayOn, fresh || !f.pointee.wasDelay, let b = f.pointee.delayBuf {
            memset(b, 0, delayCap * 2 * 4)
            f.pointee.delayWrite = 0
            f.pointee.delayNow = p.delayTime * rate
        }
        if p.reverbOn, fresh || !f.pointee.wasReverb, let b = f.pointee.reverbBuf {
            memset(b, 0, reverbCapacity * 4)
            var offset = 0
            for j in 0..<lineCount {
                let k = j % 12, channel = j / 12
                let cap = lineCapacity(k)
                let length = Int(Float(lineLength(k) + channel * 23) * rate / 44100)
                f.pointee.lines[j * 3] = Int32(offset)
                f.pointee.lines[j * 3 + 1] = Int32(max(8, min(cap, length)))
                f.pointee.lines[j * 3 + 2] = 0
                offset += cap
            }
            for i in 0..<16 { c[combLP + i] = 0 }
        }
        if fresh {
            for i in 0..<16 { c[eqState + i] = 0 }
            f.pointee.gateGain = 0
            f.pointee.compGR = 0
            f.pointee.duckNow = 1
        }
        f.pointee.wasVoice = p.voiceOn
        f.pointee.wasDelay = p.delayOn
        f.pointee.wasReverb = p.reverbOn
        f.pointee.rate = rate
        f.pointee.reset = false
        f.pointee.seen = version
    }

    // Biquad designs from the Audio EQ Cookbook, stored as b0 b1 b2 a1 a2 with a0 divided out.
    @inline(__always) private static func store(_ c: UnsafeMutablePointer<Float>, _ b0: Float, _ b1: Float, _ b2: Float,
                                                _ a0: Float, _ a1: Float, _ a2: Float) {
        c[0] = b0 / a0; c[1] = b1 / a0; c[2] = b2 / a0; c[3] = a1 / a0; c[4] = a2 / a0
    }

    private static func highPass(_ c: UnsafeMutablePointer<Float>, _ freq: Float, _ rate: Float) {
        let w = 2 * Float.pi * min(freq, 0.45 * rate) / rate
        let cs = cos(w), alpha = sin(w) / (2 * 0.7071)
        store(c, (1 + cs) / 2, -(1 + cs), (1 + cs) / 2, 1 + alpha, -2 * cs, 1 - alpha)
    }

    private static func peak(_ c: UnsafeMutablePointer<Float>, _ freq: Float, _ db: Float, _ rate: Float) {
        let w = 2 * Float.pi * min(freq, 0.45 * rate) / rate
        let a = pow(10, db / 40), cs = cos(w), alpha = sin(w) / 2      // Q of 1
        store(c, 1 + alpha * a, -2 * cs, 1 - alpha * a, 1 + alpha / a, -2 * cs, 1 - alpha / a)
    }

    private static func shelf(_ c: UnsafeMutablePointer<Float>, _ freq: Float, _ db: Float, _ rate: Float, high: Bool) {
        let w = 2 * Float.pi * min(freq, 0.45 * rate) / rate
        let a = pow(10, db / 40), cs = cos(w)
        let sq = 2 * sqrt(a) * sin(w) / 2 * Float(2).squareRoot()
        if high {
            store(c, a * ((a + 1) + (a - 1) * cs + sq), -2 * a * ((a - 1) + (a + 1) * cs), a * ((a + 1) + (a - 1) * cs - sq),
                  (a + 1) - (a - 1) * cs + sq, 2 * ((a - 1) - (a + 1) * cs), (a + 1) - (a - 1) * cs - sq)
        } else {
            store(c, a * ((a + 1) - (a - 1) * cs + sq), 2 * a * ((a - 1) - (a + 1) * cs), a * ((a + 1) - (a - 1) * cs - sq),
                  (a + 1) + (a - 1) * cs + sq, -2 * ((a - 1) + (a + 1) * cs), (a + 1) + (a - 1) * cs - sq)
        }
    }

    // MARK: Gate

    /// Shuts the channel while it is below the threshold. Opens fast, holds briefly, closes
    /// at the release time.
    private static func gate(_ f: UnsafeMutablePointer<SlotFX>, _ p: FXParams, _ left: UnsafeMutablePointer<Float>,
                             _ right: UnsafeMutablePointer<Float>, _ n: Int) {
        var g = f.pointee.gateGain
        var hold = f.pointee.gateHold
        let holdLen = f.pointee.gateHoldLen, attack = f.pointee.gateAttack, release = f.pointee.gateRel
        for i in 0..<n {
            let level = max(abs(left[i]), abs(right[i]))
            var target: Float = 0
            if level > p.gateThreshold {
                hold = holdLen
                target = 1
            } else if hold > 0 {
                hold -= 1
                target = 1
            }
            g += (target - g) * (target > g ? attack : release)
            left[i] *= g
            right[i] *= g
        }
        f.pointee.gateGain = g < 1e-6 ? 0 : g
        f.pointee.gateHold = hold
    }

    // MARK: EQ

    private static func equalise(_ f: UnsafeMutablePointer<SlotFX>, _ left: UnsafeMutablePointer<Float>,
                                 _ right: UnsafeMutablePointer<Float>, _ n: Int) {
        let bands = f.pointee.eqBands
        for band in 0..<4 where bands & (1 << Int32(band)) != 0 {
            let c = f.pointee.coef + eqCoef + band * 5
            let s = f.pointee.coef + eqState + band * 4
            let b0 = c[0], b1 = c[1], b2 = c[2], a1 = c[3], a2 = c[4]
            var l1 = s[0], l2 = s[1], r1 = s[2], r2 = s[3]
            for i in 0..<n {
                let x = left[i]
                let y = b0 * x + l1
                l1 = b1 * x - a1 * y + l2
                l2 = b2 * x - a2 * y
                left[i] = y
                let u = right[i]
                let v = b0 * u + r1
                r1 = b1 * u - a1 * v + r2
                r2 = b2 * u - a2 * v
                right[i] = v
            }
            // Keep decaying filter state from sinking into denormals.
            s[0] = abs(l1) < 1e-20 ? 0 : l1
            s[1] = abs(l2) < 1e-20 ? 0 : l2
            s[2] = abs(r1) < 1e-20 ? 0 : r1
            s[3] = abs(r2) < 1e-20 ? 0 : r2
        }
    }

    // MARK: Compressor

    /// Feed-forward, both channels linked. `compGR` is the reduction in dB being applied.
    private static func compress(_ f: UnsafeMutablePointer<SlotFX>, _ p: FXParams, _ left: UnsafeMutablePointer<Float>,
                                 _ right: UnsafeMutablePointer<Float>, _ n: Int) {
        var gr = f.pointee.compGR
        var worst = f.pointee.grPeak
        let attack = f.pointee.compAtk, release = f.pointee.compRel
        let slope = 1 - 1 / p.ratio
        for i in 0..<n {
            let level = max(abs(left[i]), abs(right[i]))
            let over = (level > 1e-6 ? 20 * log10(level) : -120) - p.compThreshold
            let target = over > 0 ? over * slope : 0
            gr = target + (gr - target) * (target > gr ? attack : release)
            let g = exp(gr * -0.115129255) * p.makeup         // 10^(-gr/20)
            left[i] *= g
            right[i] *= g
            if gr > worst { worst = gr }
        }
        f.pointee.compGR = gr < 1e-6 ? 0 : gr
        f.pointee.grPeak = worst
    }

    // MARK: Voice

    /// Pitch shift by two read heads sweeping a short delay and crossfading, then an optional
    /// 70 Hz ring modulator for the robot sound.
    private static func voice(_ f: UnsafeMutablePointer<SlotFX>, _ p: FXParams, _ buf: UnsafeMutablePointer<Float>,
                              _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ n: Int) {
        let mask = Int32(voiceLen - 1)
        let bl = buf, br = buf + voiceLen
        var w = f.pointee.voiceWrite
        var phase = f.pointee.voicePhase
        var ring = f.pointee.ringPhase
        let window = f.pointee.voiceWindow, inc = f.pointee.voiceInc, ringInc = f.pointee.ringInc
        let shifting = abs(p.pitch) > 0.01
        for i in 0..<n {
            bl[Int(w)] = left[i]
            br[Int(w)] = right[i]
            if shifting {
                phase += inc
                if phase >= 1 { phase -= 1 } else if phase < 0 { phase += 1 }
                var other = phase + 0.5
                if other >= 1 { other -= 1 }
                let g1 = 1 - abs(2 * phase - 1), g2 = 1 - g1
                var l: Float = 0, r: Float = 0
                tap(bl, br, w, phase * window, mask, g1, &l, &r)
                tap(bl, br, w, other * window, mask, g2, &l, &r)
                left[i] = l
                right[i] = r
            }
            if p.robot > 0 {
                let m = (1 - p.robot) + p.robot * sin(ring)
                ring += ringInc
                if ring > 2 * .pi { ring -= 2 * .pi }
                left[i] *= m
                right[i] *= m
            }
            w = (w + 1) & mask
        }
        f.pointee.voiceWrite = w
        f.pointee.voicePhase = phase
        f.pointee.ringPhase = ring
    }

    /// Adds one interpolated read `delay` samples behind the write position.
    @inline(__always) private static func tap(_ bl: UnsafeMutablePointer<Float>, _ br: UnsafeMutablePointer<Float>,
                                              _ write: Int32, _ delay: Float, _ mask: Int32, _ gain: Float,
                                              _ l: inout Float, _ r: inout Float) {
        let whole = Int32(delay)
        let frac = delay - Float(whole)
        let i0 = Int((write - whole) & mask), i1 = Int((write - whole - 1) & mask)
        l += gain * (bl[i0] + (bl[i1] - bl[i0]) * frac)
        r += gain * (br[i0] + (br[i1] - br[i0]) * frac)
    }

    // MARK: Delay

    /// Echo with feedback. The time glides when it is changed, like tape.
    private static func delay(_ f: UnsafeMutablePointer<SlotFX>, _ p: FXParams, _ buf: UnsafeMutablePointer<Float>,
                              _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ n: Int,
                              _ rate: Float) {
        let cap = Int32(delayCap)
        let bl = buf, br = buf + delayCap
        var w = f.pointee.delayWrite
        var now = f.pointee.delayNow
        let target = min(Float(delayCap - 2), max(1, p.delayTime * rate))
        for i in 0..<n {
            now += (target - now) * 0.0004
            let whole = Int32(now)
            let frac = now - Float(whole)
            var i0 = w - whole
            if i0 < 0 { i0 += cap }
            var i1 = i0 - 1
            if i1 < 0 { i1 += cap }
            let wl = bl[Int(i0)] + (bl[Int(i1)] - bl[Int(i0)]) * frac
            let wr = br[Int(i0)] + (br[Int(i1)] - br[Int(i0)]) * frac
            bl[Int(w)] = left[i] + wl * p.feedback + 1e-20
            br[Int(w)] = right[i] + wr * p.feedback + 1e-20
            left[i] += wl * p.delayMix
            right[i] += wr * p.delayMix
            w += 1
            if w >= cap { w = 0 }
        }
        f.pointee.delayWrite = w
        f.pointee.delayNow = now
    }

    // MARK: Reverb

    /// Freeverb: eight damped comb filters in parallel, then four allpasses, per side.
    private static func reverb(_ f: UnsafeMutablePointer<SlotFX>, _ p: FXParams, _ buf: UnsafeMutablePointer<Float>,
                               _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ n: Int) {
        let lines = f.pointee.lines
        let lp = f.pointee.coef + combLP
        let feedback = 0.7 + 0.28 * p.size
        let damp = 0.4 * p.damping
        let wet = 3 * p.reverbMix
        for i in 0..<n {
            let input = (left[i] + right[i]) * 0.015 + 1e-20
            for channel in 0..<2 {
                var sum: Float = 0
                for k in 0..<8 {
                    let m = lines + (channel * 12 + k) * 3
                    let line = buf + Int(m[0])
                    let pos = Int(m[2])
                    let y = line[pos]
                    let state = y * (1 - damp) + lp[channel * 8 + k] * damp
                    lp[channel * 8 + k] = state
                    line[pos] = input + state * feedback
                    m[2] = pos + 1 >= Int(m[1]) ? 0 : Int32(pos + 1)
                    sum += y
                }
                for k in 8..<12 {
                    let m = lines + (channel * 12 + k) * 3
                    let line = buf + Int(m[0])
                    let pos = Int(m[2])
                    let y = line[pos]
                    line[pos] = sum + y * 0.5
                    m[2] = pos + 1 >= Int(m[1]) ? 0 : Int32(pos + 1)
                    sum = y - sum
                }
                if channel == 0 { left[i] += sum * wet } else { right[i] += sum * wet }
            }
        }
    }

    // MARK: Ducker

    /// Turns this channel down while the trigger channel is above the threshold.
    private static func duck(_ f: UnsafeMutablePointer<SlotFX>, _ p: FXParams, _ trigger: Float,
                             _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ n: Int,
                             _ rate: Float) {
        var hold = f.pointee.duckHold
        if trigger > p.duckThreshold { hold = Int32(0.25 * rate) } else { hold = max(0, hold - Int32(n)) }
        let target: Float = hold > 0 ? p.duckGain : 1
        let k = target < f.pointee.duckNow ? f.pointee.duckAtk : f.pointee.duckRel
        var g = f.pointee.duckNow
        for i in 0..<n {
            g += (target - g) * k
            left[i] *= g
            right[i] *= g
        }
        f.pointee.duckNow = g
        f.pointee.duckHold = hold
    }
}
