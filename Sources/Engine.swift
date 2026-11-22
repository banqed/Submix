import Foundation
import CoreAudio
import AudioToolbox
import Accelerate

/// Everything the engine should be doing. Two equal plans need no work.
struct MixPlan: Equatable {
    var apps: [Int: [AudioObjectID]] = [:]      // slot → the app's audio process objects (sorted)
    var inputs: [Int: String] = [:]             // slot → input device UID (mic and line-in strips, sidetone)
    var output: String                          // bus A device UID
    var second: String?                         // bus B device UID
    var virtual: String?                        // mic bus device UID (the Submix Mic driver)
    var lowLatency = false                      // small IO buffer, for sidetone
}

/// What the realtime callback needs. Only raw pointers and numbers, so calling it never
/// touches reference counts or locks. A new one is swapped in whenever the layout changes.
private struct RenderContext {
    let state: UnsafeMutablePointer<Float>
    let mix: UnsafeMutablePointer<Float>        // eight work buffers: A, B, the source being mixed, and the mic bus, left and right each
    let fx: UnsafeMutablePointer<SlotFX>        // one per slot
    let rate: Float
    let tapSlots: UnsafeMutablePointer<Int32>
    let tapCount: Int
    let firstTap: Int                           // input buffers that come before the taps
    let inputs: UnsafeMutablePointer<Int32>     // (slot, input buffer index) pairs
    let inputCount: Int
    let outA: Int                               // output buffer index and stream count per bus
    let outAStreams: Int
    let outB: Int                               // -1 when there is no second output
    let outBStreams: Int
    let outM: Int                               // -1 when the mic bus is not in use
    let outMStreams: Int
    let release: Float                          // limiter recovery, per sample
}

/// Sums app taps and hardware inputs into up to three mixes: the main output (bus A), a
/// second output (bus B) and the virtual microphone (the mic bus).
///
/// Each app gets a tap that mutes the app's normal output while it is being read. The taps,
/// the input devices and the output devices sit in one private aggregate device, so a single
/// IO callback reads every source and writes both mixes on the main output's clock.
final class MixEngine {
    static let maxSlots = 32
    static let masterSlot = maxSlots            // bus A master
    static let masterBSlot = maxSlots + 1       // bus B master
    static let micSlot = maxSlots + 2           // sidetone
    static let virtualSlot = maxSlots + 3       // mic bus master
    private static let slotCount = maxSlots + 4
    private static let lowLatencyFrames: UInt32 = 128
    private static let maxFrames = 8192
    private static let limiterCeiling: Float = 0.891        // -1 dBFS

    // Per-slot state, shared with the callback as plain floats.
    private static let fields = 14
    private static let fTargetL = 0, fTargetR = 1, fTargetA = 2, fTargetB = 3
    private static let fNowL = 4, fNowR = 5, fNowA = 6, fNowB = 7
    private static let fPeakL = 8, fPeakR = 9
    private static let fMono = 10               // 0 stereo, 1 average the first two channels, 2 first channel only
    private static let fLimiter = 11            // masters only: the limiter's current gain
    private static let fTargetM = 12, fNowM = 13
    private static let gLimiterOn = slotCount * fields
    private static let gInputBuffers = gLimiterOn + 1       // debug: buffers seen by the last callback

    enum Mono: Float { case stereo = 0, average = 1, first = 2 }

    private struct Tap {
        var id: AudioObjectID
        var uid: String
        var objects: [AudioObjectID]
    }

    private let state: UnsafeMutablePointer<Float>
    private let mix: UnsafeMutablePointer<Float>
    private let fx: UnsafeMutablePointer<SlotFX>
    private var rate: Float = 48000
    private let live: UnsafeMutablePointer<UnsafeMutablePointer<RenderContext>?>
    private var taps: [Int: Tap] = [:]
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var running: MixPlan?
    private var attempted: MixPlan?
    private var attemptedAt = Date.distantPast
    private var everApplied = false
    private(set) var lastError: String?

    var isRunning: Bool { procID != nil }
    var liveSlots: Set<Int> { isRunning ? Set(taps.keys).union(running?.inputs.keys.map { $0 } ?? []) : [] }
    var debugInputBuffers: Int { Int(state[Self.gInputBuffers]) }

    init() {
        let n = Self.slotCount * Self.fields + 2
        state = .allocate(capacity: n)
        state.initialize(repeating: 0, count: n)
        for slot in [Self.masterSlot, Self.masterBSlot, Self.virtualSlot] { state[slot * Self.fields + Self.fLimiter] = 1 }
        mix = .allocate(capacity: Self.maxFrames * 8)
        mix.initialize(repeating: 0, count: Self.maxFrames * 8)
        fx = .allocate(capacity: Self.slotCount)
        for slot in 0..<Self.slotCount { (fx + slot).initialize(to: SlotFX()) }
        live = .allocate(capacity: 1)
        live.initialize(to: nil)
    }

    // MARK: Controls (safe to call at any time)

    /// A source's level on each side after fader, pan and mute, and which buses it feeds.
    func setSource(slot: Int, left: Float, right: Float, toA: Bool, toB: Bool, toMic: Bool = false,
                   mono: Mono = .stereo) {
        let s = state + slot * Self.fields
        s[Self.fTargetL] = left
        s[Self.fTargetR] = right
        s[Self.fTargetA] = toA ? 1 : 0
        s[Self.fTargetB] = toB ? 1 : 0
        s[Self.fTargetM] = toMic ? 1 : 0
        s[Self.fMono] = mono.rawValue
    }

    func setMaster(slot: Int, _ linear: Float) { state[slot * Self.fields + Self.fTargetL] = linear }

    /// A slot's effect chain. Buffers an effect needs are made here, before the callback sees it.
    func setFX(slot: Int, _ p: FXParams) {
        let f = fx + slot
        guard f.pointee.p != p else { return }
        Effects.allocate(f, for: p)
        f.pointee.p = p
        f.pointee.version &+= 1
    }

    /// What a slot's effects are doing: compressor reduction in dB (the most since the last
    /// call), and the gate's and ducker's current gain.
    func fxActivity(slot: Int) -> (reduction: Float, gate: Float, duck: Float) {
        let f = fx + slot
        let r = f.pointee.grPeak
        f.pointee.grPeak = 0
        return (r, f.pointee.gateGain, f.pointee.duckNow)
    }

    func setLimiter(_ on: Bool) { state[Self.gLimiterOn] = on ? 1 : 0 }

    /// Peak since the last call, as linear amplitude.
    func takePeak(slot: Int) -> (Float, Float) {
        let s = state + slot * Self.fields
        let p = (s[Self.fPeakL], s[Self.fPeakR])
        s[Self.fPeakL] = 0
        s[Self.fPeakR] = 0
        return p
    }

    // MARK: Matching the plan

    /// Makes the running graph match the plan (nil means stop). Does nothing if it already does.
    /// When only the set of taps changed, the running device is updated in place.
    func apply(_ requested: MixPlan?, names: [Int: String]) {
        var plan = requested
        if var p = plan {
            p.apps = p.apps.filter { !$0.value.isEmpty }
            plan = p.apps.isEmpty && p.inputs.isEmpty ? nil : p
        }
        // A failed attempt is retried now and then, not on every sync.
        if everApplied, plan == attempted, lastError == nil || Date().timeIntervalSince(attemptedAt) < 10 { return }
        everApplied = true
        attempted = plan
        attemptedAt = Date()
        lastError = nil

        guard let plan else {
            shutdown()
            return
        }
        if isRunning, let r = running, r.output == plan.output, r.second == plan.second, r.virtual == plan.virtual,
           r.inputs == plan.inputs,
           r.lowLatency == plan.lowLatency, updateTaps(plan, names) {
            running = plan
            return
        }

        stopIO()
        for (slot, tap) in taps where plan.apps[slot] != tap.objects {
            AudioHardwareDestroyProcessTap(tap.id)
            taps[slot] = nil
        }
        for (slot, objects) in plan.apps where taps[slot] == nil {
            taps[slot] = makeTap(objects, name: names[slot])
        }
        guard !taps.isEmpty || !plan.inputs.isEmpty else { return }
        startIO(plan)
    }

    func shutdown() {
        stopIO()
        for tap in taps.values { AudioHardwareDestroyProcessTap(tap.id) }
        taps = [:]
    }

    private func makeTap(_ objects: [AudioObjectID], name: String?) -> Tap? {
        let d = CATapDescription(stereoMixdownOfProcesses: objects)
        d.name = "Submix: \(name ?? "app")"
        d.uuid = UUID()
        d.isPrivate = true
        d.muteBehavior = .mutedWhenTapped
        var id = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(d, &id)
        guard status == noErr else {
            lastError = "Couldn't tap \(name ?? "app") (\(status))"
            dlog(lastError!)
            return nil
        }
        dlog("tap \(id) for \(name ?? "?") objects=\(objects)")
        return Tap(id: id, uid: d.uuid.uuidString, objects: objects)
    }

    // MARK: Starting and stopping

    private func startIO(_ plan: MixPlan) {
        let order = taps.keys.sorted()

        // Buffers arrive grouped by sub-device, in list order: main output, second output, the
        // virtual mic, then the input devices. A device used twice appears once. Taps come after all of them.
        var uids = [plan.output]
        if let second = plan.second, !uids.contains(second) { uids.append(second) }
        if let virtual = plan.virtual, !uids.contains(virtual) { uids.append(virtual) }
        for uid in Set(plan.inputs.values).sorted() where !uids.contains(uid) { uids.append(uid) }
        var inIndex: [String: Int] = [:], outIndex: [String: Int] = [:], outStreams: [String: Int] = [:]
        var inTotal = 0, outTotal = 0
        for uid in uids {
            let device = CA.device(uid: uid) ?? AudioObjectID(kAudioObjectUnknown)
            inIndex[uid] = inTotal
            outIndex[uid] = outTotal
            outStreams[uid] = CA.streamCount(device, kAudioObjectPropertyScopeOutput)
            inTotal += CA.streamCount(device, kAudioObjectPropertyScopeInput)
            outTotal += outStreams[uid]!
        }

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Submix",
            kAudioAggregateDeviceUIDKey: aggregatePrefix + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: plan.output,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: uids.map { uid -> [String: Any] in
                uid == plan.output ? [kAudioSubDeviceUIDKey: uid]
                                   : [kAudioSubDeviceUIDKey: uid, kAudioSubDeviceDriftCompensationKey: true]
            },
            kAudioAggregateDeviceTapListKey: order.map {
                [kAudioSubTapUIDKey: taps[$0]!.uid, kAudioSubTapDriftCompensationKey: true] as [String: Any]
            },
        ]
        var status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregate)
        guard status == noErr else {
            lastError = "Couldn't open the output (\(status))"
            aggregate = AudioObjectID(kAudioObjectUnknown)
            return
        }
        if plan.lowLatency {
            var frames = Self.lowLatencyFrames
            var a = propertyAddress(kAudioDevicePropertyBufferFrameSize)
            AudioObjectSetPropertyData(aggregate, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)
        }

        // Trust the device over the arithmetic for where the taps begin.
        let actualIn = CA.streamCount(aggregate, kAudioObjectPropertyScopeInput)
        var firstTap = actualIn - order.count
        if firstTap != inTotal { dlog("input layout: expected \(inTotal) device buffers, device reports \(firstTap)") }
        if firstTap < 0 { firstTap = inTotal }

        let rate = CA.value(aggregate, kAudioDevicePropertyNominalSampleRate, initial: Float64(0)) ?? 0
        self.rate = Float(max(rate, 8000))
        let pairs = plan.inputs.keys.sorted().map { ($0, inIndex[plan.inputs[$0]!] ?? 0) }
        for slot in order + pairs.map(\.0) { fadeIn(slot) }
        let secondIndex = plan.second.flatMap { $0 == plan.output ? nil : outIndex[$0] } ?? -1
        let virtualIndex = plan.virtual.flatMap { $0 == plan.output || $0 == plan.second ? nil : outIndex[$0] } ?? -1
        swap(context(order: order, firstTap: firstTap, inputs: pairs,
                     outAStreams: outStreams[plan.output] ?? 1,
                     outB: secondIndex, outBStreams: plan.second.flatMap { outStreams[$0] } ?? 0,
                     outM: virtualIndex, outMStreams: plan.virtual.flatMap { outStreams[$0] } ?? 0,
                     release: Float(exp(-1 / (0.15 * max(rate, 8000))))))

        let live = self.live
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate, nil) { _, input, _, output, _ in
            guard let c = live.pointee else { return }
            MixEngine.render(c.pointee, input, output)
        }
        if status == noErr, let procID { status = AudioDeviceStart(aggregate, procID) }
        guard status == noErr else {
            lastError = "Couldn't start audio (\(status))"
            stopIO()
            return
        }
        running = plan
        dlog("running: \(order.count) tap(s), \(pairs.count) input(s) → \(plan.output)\(plan.second.map { " + \($0)" } ?? "")\(plan.virtual.map { " + mic bus \($0)" } ?? "")")
        if debugLogging {
            let frames = CA.value(aggregate, kAudioDevicePropertyBufferFrameSize, initial: UInt32(0)) ?? 0
            dlog("  \(rate) Hz, \(frames) frames per cycle, inputs at \(pairs), second output at buffer \(secondIndex), mic bus at buffer \(virtualIndex)")
            for scope in [kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput] {
                for s in CA.array(aggregate, kAudioDevicePropertyStreams, scope, of: AudioObjectID.self) {
                    if let f = CA.value(s, kAudioStreamPropertyVirtualFormat, initial: AudioStreamBasicDescription()) {
                        dlog("  \(scope == kAudioObjectPropertyScopeInput ? "in " : "out") stream \(s): \(f.mChannelsPerFrame)ch \(f.mSampleRate)Hz flags=\(f.mFormatFlags)")
                    }
                }
            }
        }
    }

    private func stopIO() {
        if aggregate != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregate, procID)
                AudioDeviceDestroyIOProcID(aggregate, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregate)
        }
        procID = nil
        aggregate = AudioObjectID(kAudioObjectUnknown)
        running = nil
        swap(nil)
    }

    /// Swaps the tap list of the running device, so the other sources keep playing through it.
    /// Returns false if the device wouldn't take it, and the caller rebuilds from scratch.
    private func updateTaps(_ plan: MixPlan, _ names: [Int: String]) -> Bool {
        guard let old = live.pointee?.pointee else { return false }
        var next = taps
        var stale: [Tap] = []
        var created = false
        for (slot, tap) in taps where plan.apps[slot] != tap.objects {
            stale.append(tap)
            next[slot] = nil
        }
        for (slot, objects) in plan.apps where next[slot] == nil {
            if let tap = makeTap(objects, name: names[slot]) {
                next[slot] = tap
                created = true
            }
        }
        if stale.isEmpty, !created { return true }

        let before = taps.keys.sorted()
        let order = next.keys.sorted()
        // If the slots are the same (an app's processes changed) the callback's map still holds.
        // Otherwise taps go quiet for the moment the buffers and the map disagree.
        if order != before { swap(context(like: old, order: [])) }

        var list = order.map { next[$0]!.uid } as CFArray
        var a = propertyAddress(kAudioAggregateDevicePropertyTapList)
        let status = withUnsafePointer(to: &list) {
            AudioObjectSetPropertyData(aggregate, &a, 0, nil, UInt32(MemoryLayout<CFArray>.size), $0)
        }
        taps = next
        for tap in stale { AudioHardwareDestroyProcessTap(tap.id) }
        guard status == noErr else {
            dlog("tap list update refused (\(status)), rebuilding")
            return false
        }
        for sub in CA.array(aggregate, kAudioAggregateDevicePropertySubTapList, of: AudioObjectID.self) {
            var on: UInt32 = 1
            var d = propertyAddress(kAudioSubTapPropertyDriftCompensation)
            AudioObjectSetPropertyData(sub, &d, 0, nil, UInt32(MemoryLayout<UInt32>.size), &on)
        }
        if order != before {
            for slot in order where !before.contains(slot) { fadeIn(slot) }
            swap(context(like: old, order: order))
        }
        dlog("taps updated in place: \(before) → \(order)")
        return true
    }

    private func fadeIn(_ slot: Int) {
        let s = state + slot * Self.fields
        for f in [Self.fNowL, Self.fNowR, Self.fNowA, Self.fNowB, Self.fNowM] { s[f] = 0 }
        fx[slot].reset = true          // no echoes left over from whatever used the slot before
    }

    // MARK: Render contexts

    private func context(order: [Int], firstTap: Int, inputs: [(Int, Int)], outAStreams: Int, outB: Int,
                         outBStreams: Int, outM: Int = -1, outMStreams: Int = 0,
                         release: Float) -> UnsafeMutablePointer<RenderContext> {
        let tapSlots = UnsafeMutablePointer<Int32>.allocate(capacity: max(order.count, 1))
        for (i, slot) in order.enumerated() { tapSlots[i] = Int32(slot) }
        let pairs = UnsafeMutablePointer<Int32>.allocate(capacity: max(inputs.count * 2, 1))
        for (i, p) in inputs.enumerated() {
            pairs[i * 2] = Int32(p.0)
            pairs[i * 2 + 1] = Int32(p.1)
        }
        let c = UnsafeMutablePointer<RenderContext>.allocate(capacity: 1)
        c.initialize(to: RenderContext(state: state, mix: mix, fx: fx, rate: rate, tapSlots: tapSlots, tapCount: order.count,
                                       firstTap: firstTap, inputs: pairs, inputCount: inputs.count, outA: 0,
                                       outAStreams: outAStreams, outB: outB, outBStreams: outBStreams,
                                       outM: outM, outMStreams: outMStreams, release: release))
        return c
    }

    /// The same layout with a different set of taps.
    private func context(like c: RenderContext, order: [Int]) -> UnsafeMutablePointer<RenderContext> {
        let inputs = (0..<c.inputCount).map { (Int(c.inputs[$0 * 2]), Int(c.inputs[$0 * 2 + 1])) }
        return context(order: order, firstTap: c.firstTap, inputs: inputs, outAStreams: c.outAStreams, outB: c.outB,
                       outBStreams: c.outBStreams, outM: c.outM, outMStreams: c.outMStreams, release: c.release)
    }

    /// Hands the callback a new context. The old one is freed later, once no callback can still hold it.
    private func swap(_ new: UnsafeMutablePointer<RenderContext>?) {
        let old = live.pointee
        live.pointee = new
        guard let old else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            old.pointee.tapSlots.deallocate()
            old.pointee.inputs.deallocate()
            old.deallocate()
        }
    }

    /// Runs samples through the master stage alone, for checking the limiter without making sound.
    func masterProbe(_ samples: [Float], rate: Double) -> [Float] {
        var left = samples, right = samples
        self.rate = Float(rate)
        let c = context(order: [], firstTap: 0, inputs: [], outAStreams: 1, outB: -1, outBStreams: 0,
                        release: Float(exp(-1 / (0.15 * rate))))
        Self.master(c.pointee, Self.masterSlot, &left, &right, samples.count)
        c.pointee.tapSlots.deallocate()
        c.pointee.inputs.deallocate()
        c.deallocate()
        return left
    }

    /// Runs samples through one slot's effect chain alone, in blocks, without making sound.
    /// `trigger` is the level the ducker's trigger slot is given.
    func fxProbe(slot: Int, _ samples: [Float], rate: Float, trigger: Float = 0) -> (left: [Float], right: [Float]) {
        var left = samples, right = samples
        var at = 0
        while at < samples.count {
            let n = min(512, samples.count - at)
            Effects.beginCycle(fx, Self.slotCount)
            let t = Int(fx[slot].p.duckSlot)
            if t >= 0 { fx[t].level = trigger }
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in
                    Effects.process(fx + slot, fx, Self.slotCount, l.baseAddress! + at, r.baseAddress! + at, n, rate)
                }
            }
            at += n
        }
        return (left, right)
    }

    // MARK: Realtime callback

    private static func render(_ c: RenderContext, _ input: UnsafePointer<AudioBufferList>,
                               _ output: UnsafeMutablePointer<AudioBufferList>) {
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outs = UnsafeMutableAudioBufferListPointer(output)
        for i in 0..<outs.count {
            if let d = outs[i].mData { memset(d, 0, Int(outs[i].mDataByteSize)) }
        }
        c.state[gInputBuffers] = Float(ins.count)
        guard outs.count > c.outA else { return }
        let outChannels = Int(outs[c.outA].mNumberChannels)
        guard outChannels > 0 else { return }
        let n = min(Int(outs[c.outA].mDataByteSize) / (4 * outChannels), maxFrames)
        guard n > 0 else { return }
        let aL = c.mix, aR = c.mix + maxFrames, bL = c.mix + 2 * maxFrames, bR = c.mix + 3 * maxFrames
        vDSP_vclr(aL, 1, vDSP_Length(n))
        vDSP_vclr(aR, 1, vDSP_Length(n))
        vDSP_vclr(bL, 1, vDSP_Length(n))
        vDSP_vclr(bR, 1, vDSP_Length(n))
        let mL = c.mix + 6 * maxFrames, mR = c.mix + 7 * maxFrames
        vDSP_vclr(mL, 1, vDSP_Length(n))
        vDSP_vclr(mR, 1, vDSP_Length(n))
        Effects.beginCycle(c.fx, slotCount)

        // Hardware inputs sit at fixed buffers before the taps.
        for k in 0..<c.inputCount {
            let index = Int(c.inputs[k * 2 + 1])
            if index < ins.count, index < c.firstTap {
                mixIn(c, ins[index], Int(c.inputs[k * 2]), n)
            }
        }
        // The taps are the last buffers. If the count is off, the device is mid-change: skip them.
        if ins.count == c.firstTap + c.tapCount {
            for t in 0..<c.tapCount { mixIn(c, ins[c.firstTap + t], Int(c.tapSlots[t]), n) }
        }

        if c.fx[masterSlot].p.active { Effects.process(c.fx + masterSlot, c.fx, slotCount, aL, aR, n, c.rate) }
        master(c, masterSlot, aL, aR, n)
        write(outs, c.outA, c.outAStreams, aL, aR, n)
        if c.outB >= 0 {
            if c.fx[masterBSlot].p.active { Effects.process(c.fx + masterBSlot, c.fx, slotCount, bL, bR, n, c.rate) }
            master(c, masterBSlot, bL, bR, n)
            write(outs, c.outB, c.outBStreams, bL, bR, n)
        }
        if c.outM >= 0 {
            if c.fx[virtualSlot].p.active { Effects.process(c.fx + virtualSlot, c.fx, slotCount, mL, mR, n, c.rate) }
            master(c, virtualSlot, mL, mR, n)
            write(outs, c.outM, c.outMStreams, mL, mR, n)
        }
    }

    /// Adds one source to both buses: its effects first, then its gains ramped across the buffer.
    @inline(__always)
    private static func mixIn(_ c: RenderContext, _ b: AudioBuffer, _ slot: Int, _ n: Int) {
        let ch = Int(b.mNumberChannels)
        guard ch > 0, let p = b.mData?.assumingMemoryBound(to: Float.self) else { return }
        let frames = min(n, Int(b.mDataByteSize) / (4 * ch))
        guard frames > 0 else { return }
        let s = c.state + slot * fields

        // Left and right are each a blend of the first two channels.
        let mode = ch > 1 ? s[fMono] : 2
        let second = ch > 1 ? 1 : 0
        let l0: Float = mode == 1 ? 0.5 : 1, l1: Float = mode == 1 ? 0.5 : 0
        let r0: Float = mode == 0 ? 0 : (mode == 1 ? 0.5 : 1), r1: Float = mode == 0 ? 1 : (mode == 1 ? 0.5 : 0)

        // Lay the source out as plain left and right, run its effects, then mix it in.
        let sL = c.mix + 4 * maxFrames, sR = c.mix + 5 * maxFrames
        for i in 0..<frames {
            let x0 = p[i * ch], x1 = p[i * ch + second]
            sL[i] = l0 * x0 + l1 * x1
            sR[i] = r0 * x0 + r1 * x1
        }
        if c.fx[slot].p.active { Effects.process(c.fx + slot, c.fx, slotCount, sL, sR, frames, c.rate) }

        var gl = s[fNowL], gr = s[fNowR], ga = s[fNowA], gb = s[fNowB], gm = s[fNowM]
        let inv = 1 / Float(frames)
        let dl = (s[fTargetL] - gl) * inv, dr = (s[fTargetR] - gr) * inv
        let da = (s[fTargetA] - ga) * inv, db = (s[fTargetB] - gb) * inv, dm = (s[fTargetM] - gm) * inv
        let aL = c.mix, aR = c.mix + maxFrames, bL = c.mix + 2 * maxFrames, bR = c.mix + 3 * maxFrames
        let mL = c.mix + 6 * maxFrames, mR = c.mix + 7 * maxFrames
        var peakL: Float = 0, peakR: Float = 0
        for i in 0..<frames {
            gl += dl; gr += dr; ga += da; gb += db; gm += dm
            let l = sL[i] * gl
            let r = sR[i] * gr
            aL[i] += l * ga
            aR[i] += r * ga
            bL[i] += l * gb
            bR[i] += r * gb
            mL[i] += l * gm
            mR[i] += r * gm
            peakL = max(peakL, abs(l))
            peakR = max(peakR, abs(r))
        }
        s[fNowL] = s[fTargetL]; s[fNowR] = s[fTargetR]; s[fNowA] = s[fTargetA]; s[fNowB] = s[fTargetB]
        s[fNowM] = s[fTargetM]
        if peakL > s[fPeakL] { s[fPeakL] = peakL }
        if peakR > s[fPeakR] { s[fPeakR] = peakR }
    }

    /// Master gain and meter, then the limiter: it turns the mix down the instant it would pass
    /// the ceiling and lets it back up slowly, so a hot sum is squeezed instead of clipped.
    /// A hard ceiling follows either way.
    @inline(__always)
    private static func master(_ c: RenderContext, _ slot: Int, _ left: UnsafeMutablePointer<Float>,
                               _ right: UnsafeMutablePointer<Float>, _ n: Int) {
        let m = c.state + slot * fields
        let target = m[fTargetL]
        var g = m[fNowL]
        let step = (target - g) / Float(n)
        let limiting = c.state[gLimiterOn] != 0
        var lim = m[fLimiter]
        var peakL: Float = 0, peakR: Float = 0
        for i in 0..<n {
            g += step
            var l = left[i] * g
            var r = right[i] * g
            peakL = max(peakL, abs(l))
            peakR = max(peakR, abs(r))
            if limiting {
                let level = max(abs(l), abs(r))
                let need = level > limiterCeiling ? limiterCeiling / level : 1
                lim = need < lim ? need : need + (lim - need) * c.release
                l *= lim
                r *= lim
            }
            left[i] = min(1, max(-1, l))
            right[i] = min(1, max(-1, r))
        }
        m[fNowL] = target
        m[fLimiter] = limiting ? lim : 1
        if peakL > m[fPeakL] { m[fPeakL] = peakL }
        if peakR > m[fPeakR] { m[fPeakR] = peakR }
    }

    /// Writes a stereo mix to a device whose channels may be interleaved, split over two
    /// streams, or mono.
    @inline(__always)
    private static func write(_ outs: UnsafeMutableAudioBufferListPointer, _ index: Int, _ streams: Int,
                              _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ n: Int) {
        guard index >= 0, index < outs.count, let o0 = outs[index].mData?.assumingMemoryBound(to: Float.self) else { return }
        let ch = Int(outs[index].mNumberChannels)
        guard ch > 0 else { return }
        let frames = min(n, Int(outs[index].mDataByteSize) / (4 * ch))
        if ch >= 2 {
            for i in 0..<frames {
                o0[i * ch] = left[i]
                o0[i * ch + 1] = right[i]
            }
        } else if streams >= 2, index + 1 < outs.count, outs[index + 1].mNumberChannels == 1,
                  let o1 = outs[index + 1].mData?.assumingMemoryBound(to: Float.self) {
            let n1 = min(frames, Int(outs[index + 1].mDataByteSize) / 4)
            for i in 0..<frames { o0[i] = left[i] }
            for i in 0..<n1 { o1[i] = right[i] }
        } else {
            for i in 0..<frames { o0[i] = 0.5 * (left[i] + right[i]) }
        }
    }
}
