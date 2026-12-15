import SwiftUI
import AppKit
import CoreAudio
import AVFoundation

// MARK: - Fader law

/// Fader and meter share one scale: linear in dB from -48 to +6, with the very bottom meaning off.
enum Taper {
    static let minDb = -48.0
    static let maxDb = 6.0
    static let off = -100.0
    private static let floor = 0.03      // fader travel below this is "off"

    static func db(at pos: Double) -> Double {
        pos <= floor ? off : minDb + (pos - floor) / (1 - floor) * (maxDb - minDb)
    }

    static func pos(of db: Double) -> Double {
        db <= minDb ? (db <= off ? 0 : floor) : min(1, floor + (db - minDb) / (maxDb - minDb) * (1 - floor))
    }

    static func linear(_ db: Double) -> Float { db <= off ? 0 : Float(pow(10, db / 20)) }

    static func pos(ofLevel level: Float) -> Double {
        level <= 0.0001 ? 0 : pos(of: 20 * log10(Double(level)))
    }

    static func label(_ db: Double) -> String {
        if db <= off { return "off" }
        let r = (db * 10).rounded() / 10
        return r == 0 ? "0.0 dB" : String(format: "%+.1f dB", r)
    }
}

// MARK: - Data

/// One strip: an app (all of its audio processes) or a hardware input such as a mic or line-in.
struct Channel: Codable, Identifiable, Equatable {
    static let inputPrefix = "input:"

    var id: String                  // bundle ID, "input:" + device UID, or SystemSounds.id
    var name: String
    var db = 0.0
    var pan = 0.0                   // -1 left … +1 right
    var muted = false
    var solo = false
    var toA = true                  // feeds the main output
    var toB = false                 // feeds the second output
    var toMic = false               // feeds the virtual microphone
    var mono = true                 // inputs only: first channel to both sides
    var slot = 0                    // engine slot, reassigned on load
    var fx = FX()

    var isInput: Bool { id.hasPrefix(Self.inputPrefix) }
    var inputUID: String? { isInput ? String(id.dropFirst(Self.inputPrefix.count)) : nil }
    var short: String {
        if id == SystemSounds.id { return "Sounds" }
        return name.replacingOccurrences(of: "Google ", with: "").replacingOccurrences(of: "Microsoft ", with: "")
            .replacingOccurrences(of: "MacBook Pro ", with: "").replacingOccurrences(of: "Microphone", with: "Mic")
    }

    init(id: String, name: String, slot: Int = 0) {
        self.id = id
        self.name = name
        self.slot = slot
    }

    enum CodingKeys: String, CodingKey { case id, name, db, pan, muted, solo, toA, toB, toMic, mono, slot, fx }

    /// Fields added after v0.1 fall back to their defaults, so older settings still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        db = try c.decodeIfPresent(Double.self, forKey: .db) ?? 0
        pan = try c.decodeIfPresent(Double.self, forKey: .pan) ?? 0
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted) ?? false
        solo = try c.decodeIfPresent(Bool.self, forKey: .solo) ?? false
        toA = try c.decodeIfPresent(Bool.self, forKey: .toA) ?? true
        toB = try c.decodeIfPresent(Bool.self, forKey: .toB) ?? false
        toMic = try c.decodeIfPresent(Bool.self, forKey: .toMic) ?? false
        mono = try c.decodeIfPresent(Bool.self, forKey: .mono) ?? true
        slot = try c.decodeIfPresent(Int.self, forKey: .slot) ?? 0
        // Effects saved by a version with different settings start over instead of losing the strip.
        fx = (try? c.decodeIfPresent(FX.self, forKey: .fx)) ?? FX()
    }
}

struct Candidate: Identifiable, Hashable {
    let id: String
    let name: String
    let playing: Bool
}

/// A saved mixer setup: the strips with their levels, pans, mutes and routing, plus the masters
/// and sidetone. Devices are left out, so a scene works whatever is plugged in.
struct MixScene: Codable, Equatable {
    var name: String
    var channels: [Channel]
    var masterDb: Double
    var masterBDb: Double
    var sidetone: Bool
    var sidetoneDb: Double
    var masterFX: FX?
    var masterBFX: FX?
    var micDb: Double?
    var micFX: FX?
}

/// What the effects in open editors are doing, refreshed with the meters.
final class FXActivity: ObservableObject {
    /// Editor key → compressor reduction (dB), gate gain, ducker gain.
    @Published var values: [String: SIMD3<Float>] = [:]
}

/// Meter levels live apart from the mixer so 30 updates a second only redraw the meters.
final class Meters: ObservableObject {
    @Published var levels: [Int: SIMD2<Float>] = [:]
}

// MARK: - Mixer

@MainActor
final class Mixer: ObservableObject {
    static let systemDefault = ""
    static let off = ""

    @Published var channels: [Channel] = [] { didSet { if channels != oldValue { saveChannels(); pushGains(); scheduleSync(0) } } }
    @Published var masterDb: Double { didSet { defaults.set(masterDb, forKey: "masterDb"); pushGains() } }
    @Published var masterMuted = false { didSet { pushGains() } }
    @Published var masterBDb: Double { didSet { defaults.set(masterBDb, forKey: "masterBDb"); pushGains() } }
    @Published var masterBMuted = false { didSet { pushGains() } }
    @Published var masterFX = FX() { didSet { saveFX(masterFX, "masterFX"); pushGains() } }
    @Published var masterBFX = FX() { didSet { saveFX(masterBFX, "masterBFX"); pushGains() } }
    /// The mic bus master: what the Submix Mic virtual microphone carries.
    @Published var micDb: Double { didSet { defaults.set(micDb, forKey: "micDb"); pushGains() } }
    @Published var micMuted = false { didSet { pushGains() } }
    @Published var micFX = FX() { didSet { saveFX(micFX, "micFX"); pushGains() } }
    @Published var outputUID: String { didSet { defaults.set(outputUID, forKey: "outputUID"); rememberNames(); scheduleSync(0) } }
    /// A second output with its own mix (bus B), for a recorder or a monitor. Empty means off.
    @Published var secondUID: String {
        didSet { defaults.set(secondUID, forKey: "secondUID"); rememberNames(); pushGains(); scheduleSync(0) }
    }
    @Published var limiter: Bool { didSet { defaults.set(limiter, forKey: "limiter"); pushGains() } }
    @Published var bypass = false { didSet { scheduleSync(0) } }
    /// Sidetone: your own microphone, fed into the main mix so you can hear yourself.
    @Published var sidetone: Bool {
        didSet {
            defaults.set(sidetone, forKey: "sidetone")
            askForMicrophone()
            scheduleSync(0)
        }
    }
    @Published var sidetoneDb: Double { didSet { defaults.set(sidetoneDb, forKey: "sidetoneDb"); pushGains() } }
    /// Which microphone sidetone uses. Empty follows the system's input device.
    @Published var sidetoneMic: String { didSet { defaults.set(sidetoneMic, forKey: "sidetoneMic"); rememberNames(); scheduleSync(0) } }
    static let sidetoneLevels: [Double] = [6, 0, -6, -12, -18, -24, -30]

    @Published private(set) var scenes: [MixScene] = []
    @Published var sceneName = ""
    /// Keep running from the menu bar when the window is closed.
    @Published var menuBar: Bool { didSet { defaults.set(menuBar, forKey: "menuBar") } }

    @Published private(set) var devices: [AudioDevice] = []
    /// The Submix Mic driver's device, when it is installed and loaded.
    @Published private(set) var virtualMic: AudioDevice?
    /// True while the driver is being installed or removed. The engine is stopped meanwhile.
    @Published private(set) var micBusy = false
    @Published private(set) var micError = ""
    @Published private(set) var inputs: [AudioDevice] = []
    @Published private(set) var candidates: [Candidate] = []
    @Published private(set) var live: Set<String> = []
    @Published private(set) var permission = CapturePermission.status
    @Published private(set) var micPermission = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published private(set) var status = ""

    let meters = Meters()
    let fxActivity = FXActivity()
    /// Keys of the effect editors that are open, so only their activity is read.
    var fxOpen: Set<String> = []
    static let masterKey = "master:A", masterBKey = "master:B", micKey = "master:Mic"
    private let engine = MixEngine()
    private let defaults = UserDefaults.standard
    private var syncPending = false
    private var timers: [Timer] = []

    var secondOn: Bool { secondUID != Self.off }
    /// The mic bus exists while the virtual microphone driver is installed.
    var micBusOn: Bool { virtualMic != nil }
    /// With only one place to send to, every strip goes there and the A box is not shown.
    var routingOn: Bool { secondOn || micBusOn }
    var hasInputs: Bool { channels.contains { $0.isInput } }
    private var wantsMic: Bool { sidetone || hasInputs }

    init() {
        masterDb = defaults.object(forKey: "masterDb") as? Double ?? 0
        masterBDb = defaults.object(forKey: "masterBDb") as? Double ?? 0
        micDb = defaults.object(forKey: "micDb") as? Double ?? 0
        outputUID = defaults.string(forKey: "outputUID") ?? Self.systemDefault
        secondUID = defaults.string(forKey: "secondUID") ?? Self.off
        limiter = defaults.object(forKey: "limiter") as? Bool ?? true
        sidetone = defaults.bool(forKey: "sidetone")
        sidetoneDb = defaults.object(forKey: "sidetoneDb") as? Double ?? -12
        sidetoneMic = defaults.string(forKey: "sidetoneMic") ?? Self.systemDefault
        menuBar = defaults.object(forKey: "menuBar") as? Bool ?? true
        if let data = defaults.data(forKey: "channels"),
           var saved = try? JSONDecoder().decode([Channel].self, from: data) {
            saved = Array(saved.prefix(MixEngine.maxSlots))
            for i in saved.indices { saved[i].slot = i }
            channels = saved
        }
        for (key, path) in [("masterFX", \Mixer.masterFX), ("masterBFX", \Mixer.masterBFX), ("micFX", \Mixer.micFX)] {
            if let data = defaults.data(forKey: key), let saved = try? JSONDecoder().decode(FX.self, from: data) {
                self[keyPath: path] = saved
            }
        }
        if let data = defaults.data(forKey: "scenes"),
           let saved = try? JSONDecoder().decode([MixScene].self, from: data) {
            scenes = saved
        }
        // v0.5 used the second output for the virtual mic. It has its own bus now.
        if secondUID == VirtualMic.uid {
            secondUID = Self.off
            for i in channels.indices where channels[i].toB {
                channels[i].toB = false
                channels[i].toMic = true
            }
            defaults.set(Self.off, forKey: "secondUID")
            saveChannels()
        }
        pushGains()
        listen()
        sync()
        if channels.contains(where: { !$0.isInput }) { askIfUndecided() }
        askForMicrophone()
    }

    // MARK: Channels

    func add(_ c: Candidate) {
        addChannel(id: c.id, name: c.name)
        askIfUndecided()
    }

    /// A hardware input as a strip.
    func add(input d: AudioDevice) {
        addChannel(id: Channel.inputPrefix + d.uid, name: d.name)
        askForMicrophone()
    }

    private func addChannel(id: String, name: String) {
        guard !channels.contains(where: { $0.id == id }), let slot = freeSlot(in: channels) else { return }
        channels.append(Channel(id: id, name: name, slot: slot))
    }

    private func freeSlot(in list: [Channel]) -> Int? {
        let used = Set(list.map(\.slot))
        return (0..<MixEngine.maxSlots).first { !used.contains($0) }
    }

    func remove(_ id: String) { channels.removeAll { $0.id == id } }

    func binding(_ id: String) -> Binding<Channel> {
        Binding(
            get: { self.channels.first { $0.id == id } ?? Channel(id: id, name: "") },
            set: { new in if let i = self.channels.firstIndex(where: { $0.id == id }) { self.channels[i] = new } })
    }

    /// Input devices that aren't strips yet.
    var inputCandidates: [AudioDevice] {
        let mine = Set(channels.compactMap(\.inputUID))
        return inputs.filter { !mine.contains($0.uid) }
    }

    private func saveChannels() {
        if let data = try? JSONEncoder().encode(channels) { defaults.set(data, forKey: "channels") }
    }

    private func pushGains() {
        let anySolo = channels.contains { $0.solo }
        for c in channels {
            let audible = !c.muted && (!anySolo || c.solo)
            let g = audible ? Taper.linear(c.db) : 0
            // Balance law: centre is unity on both sides, panning turns the far side down.
            engine.setSource(slot: c.slot,
                             left: g * Float(c.pan > 0 ? 1 - c.pan : 1),
                             right: g * Float(c.pan < 0 ? 1 + c.pan : 1),
                             toA: routingOn ? c.toA : true, toB: secondOn && c.toB, toMic: micBusOn && c.toMic,
                             mono: c.isInput && c.mono ? .first : .stereo)
        }
        // Effects. A strip that another one ducks from has its level tracked.
        let triggers = Set(channels.filter { $0.fx.duckOn }.map(\.fx.duckSource))
        for c in channels {
            let source = channels.first { $0.id == c.fx.duckSource && $0.id != c.id }
            engine.setFX(slot: c.slot, c.fx.params(duckSlot: source?.slot ?? -1, isTrigger: triggers.contains(c.id)))
        }
        engine.setFX(slot: MixEngine.masterSlot, masterFX.params(duckSlot: -1, isTrigger: false))
        engine.setFX(slot: MixEngine.masterBSlot, masterBFX.params(duckSlot: -1, isTrigger: false))
        engine.setFX(slot: MixEngine.virtualSlot, micFX.params(duckSlot: -1, isTrigger: false))

        let side = Taper.linear(sidetoneDb)
        engine.setSource(slot: MixEngine.micSlot, left: side, right: side, toA: true, toB: false, mono: .average)
        engine.setMaster(slot: MixEngine.masterSlot, masterMuted ? 0 : Taper.linear(masterDb))
        engine.setMaster(slot: MixEngine.masterBSlot, masterBMuted ? 0 : Taper.linear(masterBDb))
        engine.setMaster(slot: MixEngine.virtualSlot, micMuted ? 0 : Taper.linear(micDb))
        engine.setLimiter(limiter)
    }

    // MARK: Effects

    /// An editor is opened for a key: a channel ID, or one of the master keys.
    func fxBinding(_ key: String) -> Binding<FX> {
        switch key {
        case Self.masterKey: return Binding(get: { self.masterFX }, set: { self.masterFX = $0 })
        case Self.masterBKey: return Binding(get: { self.masterBFX }, set: { self.masterBFX = $0 })
        case Self.micKey: return Binding(get: { self.micFX }, set: { self.micFX = $0 })
        default:
            return Binding(
                get: { self.channels.first { $0.id == key }?.fx ?? FX() },
                set: { new in if let i = self.channels.firstIndex(where: { $0.id == key }) { self.channels[i].fx = new } })
        }
    }

    /// Nil once the channel is gone.
    func fxTitle(_ key: String) -> String? {
        switch key {
        case Self.masterKey: return routingOn ? "Master A" : "Master"
        case Self.masterBKey: return "Master B"
        case Self.micKey: return "Mic Out"
        default: return channels.first { $0.id == key }?.name
        }
    }

    private func fxSlot(_ key: String) -> Int? {
        switch key {
        case Self.masterKey: return MixEngine.masterSlot
        case Self.masterBKey: return MixEngine.masterBSlot
        case Self.micKey: return MixEngine.virtualSlot
        default: return channels.first { $0.id == key }?.slot
        }
    }

    private func saveFX(_ fx: FX, _ key: String) {
        if let data = try? JSONEncoder().encode(fx) { defaults.set(data, forKey: key) }
    }

    // MARK: Devices

    /// Popup entries: system default, every connected output, and the saved one if it's away.
    var outputOptions: [String] { options(first: Self.systemDefault, devices, saved: outputUID) }
    var secondOptions: [String] { options(first: Self.off, devices, saved: secondUID) }
    var micOptions: [String] { options(first: Self.systemDefault, inputs, saved: sidetoneMic) }

    func outputTitle(_ uid: String) -> String { title(uid, first: "System Default", devices, key: "outputName") }
    func secondTitle(_ uid: String) -> String { title(uid, first: "Off", devices, key: "secondName") }
    func micTitle(_ uid: String) -> String { title(uid, first: "System Default", inputs, key: "sidetoneMicName") }

    private func options(first: String, _ list: [AudioDevice], saved: String) -> [String] {
        var o = [first] + list.map(\.uid)
        if !o.contains(saved) { o.append(saved) }
        return o
    }

    private func title(_ uid: String, first: String, _ list: [AudioDevice], key: String) -> String {
        if uid.isEmpty { return first }
        if let d = list.first(where: { $0.uid == uid }) { return Self.clip(d.name) }
        return Self.clip(defaults.string(forKey: key) ?? "Saved device") + " (not connected)"
    }

    private static func clip(_ s: String) -> String { s.count > 26 ? s.prefix(25) + "…" : s }

    /// Device names are kept so a popup can still name a device that has been unplugged.
    private func rememberNames() {
        for (uid, list, key) in [(outputUID, devices, "outputName"), (secondUID, devices, "secondName"),
                                 (sidetoneMic, inputs, "sidetoneMicName")] {
            if let d = list.first(where: { $0.uid == uid }) { defaults.set(d.name, forKey: key) }
        }
    }

    // MARK: Virtual microphone

    /// Installs or removes the Submix Mic driver. That restarts the Mac's audio service, which
    /// cuts Submix off from it, so Submix stops mixing first and reopens itself afterwards.
    func changeVirtualMic(install: Bool) {
        guard !micBusy else { return }
        micBusy = true
        micError = ""
        sync()
        VirtualMic.change(install: install) { [weak self] error in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let error {
                    self.micBusy = false
                    self.micError = error
                    self.sync()
                    return
                }
                self.shutdown()
                let relaunch = Process()
                relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
                relaunch.arguments = ["-c", "sleep 2; open \"$0\"", Bundle.main.bundlePath]
                try? relaunch.run()
                NSApp.terminate(nil)
            }
        }
    }

    // MARK: Scenes

    /// Saves the current setup under the name in the field, replacing a scene of the same name.
    func saveScene() {
        let name = sceneName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let scene = MixScene(name: name, channels: channels, masterDb: masterDb, masterBDb: masterBDb,
                             sidetone: sidetone, sidetoneDb: sidetoneDb, masterFX: masterFX, masterBFX: masterBFX,
                             micDb: micDb, micFX: micFX)
        if let i = scenes.firstIndex(where: { $0.name == name }) { scenes[i] = scene } else { scenes.append(scene) }
        sceneName = name
        saveScenes()
    }

    func recall(_ name: String) {
        guard let scene = scenes.first(where: { $0.name == name }) else { return }
        // Strips that are already up keep their engine slot, so their audio carries on unbroken.
        var next: [Channel] = []
        for var c in scene.channels.prefix(MixEngine.maxSlots) {
            c.slot = channels.first { $0.id == c.id }?.slot ?? -1
            next.append(c)
        }
        var used = Set(next.map(\.slot))
        for i in next.indices where next[i].slot < 0 {
            let slot = (0..<MixEngine.maxSlots).first { !used.contains($0) } ?? 0
            next[i].slot = slot
            used.insert(slot)
        }
        channels = next
        masterDb = scene.masterDb
        masterBDb = scene.masterBDb
        sidetoneDb = scene.sidetoneDb
        if let fx = scene.masterFX { masterFX = fx }
        if let fx = scene.masterBFX { masterBFX = fx }
        if let db = scene.micDb { micDb = db }
        if let fx = scene.micFX { micFX = fx }
        if sidetone != scene.sidetone { sidetone = scene.sidetone }
        sceneName = name
        if next.contains(where: { !$0.isInput }) { askIfUndecided() }
        askForMicrophone()
    }

    func deleteScene() {
        scenes.removeAll { $0.name == sceneName }
        sceneName = ""
        saveScenes()
    }

    private func saveScenes() {
        if let data = try? JSONEncoder().encode(scenes) { defaults.set(data, forKey: "scenes") }
    }

    // MARK: Permission

    /// The system prompt waits until there's something to mix, so it never appears out of nowhere.
    private func askIfUndecided() {
        if CapturePermission.status == .undetermined, !debugLogging { requestPermission() }
    }

    func requestPermission() {
        if CapturePermission.status == .denied {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
        } else {
            CapturePermission.request { [weak self] _ in
                MainActor.assumeIsolated { self?.sync() }
            }
        }
    }

    /// Asks for the microphone the first time sidetone or an input strip needs it.
    private func askForMicrophone() {
        guard wantsMic, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined, !debugLogging else { return }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.sync() } }
        }
    }

    func openMicrophoneSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }

    // MARK: Keeping the engine in step

    private func listen() {
        for selector in [kAudioHardwarePropertyProcessObjectList, kAudioHardwarePropertyDevices,
                         kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice] {
            var a = propertyAddress(selector)
            AudioObjectAddPropertyListenerBlock(systemObject, &a, .main) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.scheduleSync(0.2) }
            }
        }
        // Catches anything the listeners miss: apps that start or stop playing, permission changes.
        timers.append(Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.readMeters() }
        })
        for t in timers { RunLoop.main.add(t, forMode: .common) }
    }

    private func scheduleSync(_ delay: TimeInterval) {
        guard !syncPending else { return }
        syncPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                self?.syncPending = false
                self?.sync()
            }
        }
    }

    func sync() {
        let perm = CapturePermission.status
        if perm != permission { permission = perm }
        let micPerm = AVCaptureDevice.authorizationStatus(for: .audio)
        if micPerm != micPermission { micPermission = micPerm }

        // The virtual mic is only ever the mic bus: never an output you pick, never a source.
        let outputs = CA.outputDevices()
        let found = outputs.filter { $0.uid != VirtualMic.uid }
        let foundInputs = CA.inputDevices().filter { $0.uid != VirtualMic.uid }
        let foundMic = outputs.first { $0.uid == VirtualMic.uid }
        if found != devices || foundInputs != inputs || foundMic != virtualMic {
            devices = found
            inputs = foundInputs
            virtualMic = foundMic
            rememberNames()
            pushGains()         // routing depends on whether the mic bus exists
        }

        let audio = CA.audioByApp()
        let mine = Set(channels.map(\.id))
        var list: [Candidate] = []
        var seen = mine
        for app in NSWorkspace.shared.runningApplications
        where app.activationPolicy == .regular && app.processIdentifier != getpid() {
            guard let id = app.bundleIdentifier, seen.insert(id).inserted else { continue }
            list.append(Candidate(id: id, name: app.localizedName ?? id, playing: audio[id]?.playing ?? false))
        }
        // System Sounds is always on offer: it only plays for a moment at a time.
        for (id, a) in audio where (a.playing || id == SystemSounds.id) && seen.insert(id).inserted {   // and menu bar and background players
            list.append(Candidate(id: id, name: a.name, playing: true))
        }
        list.sort { ($0.playing ? 0 : 1, $0.name.lowercased()) < ($1.playing ? 0 : 1, $1.name.lowercased()) }
        if list != candidates { candidates = list }

        let target = outputUID == Self.systemDefault ? CA.defaultOutputUID() : outputUID
        let connected = target.flatMap { t in found.first { $0.uid == t } }
        let second = secondOn ? found.first { $0.uid == secondUID && $0.uid != connected?.uid } : nil
        // The mic bus only opens the driver while some strip is sending to it.
        let micBus = channels.contains { $0.toMic } ? foundMic : nil
        let micUID = sidetoneMic == Self.systemDefault ? CA.defaultInputUID() : sidetoneMic
        let mic = sidetone && micPerm == .authorized ? foundInputs.first { $0.uid == micUID } : nil

        var plan = MixPlan(output: connected?.uid ?? "", second: second?.uid, virtual: micBus?.uid, lowLatency: mic != nil)
        var names: [Int: String] = [:]
        for c in channels {
            names[c.slot] = c.name
            if let uid = c.inputUID {
                if micPerm == .authorized, foundInputs.contains(where: { $0.uid == uid }) { plan.inputs[c.slot] = uid }
            } else if perm == .granted {
                plan.apps[c.slot] = audio[c.id]?.objects ?? []
            }
        }
        if let mic { plan.inputs[MixEngine.micSlot] = mic.uid }
        engine.apply(bypass || micBusy || connected == nil ? nil : plan, names: names)

        let liveSlots = engine.liveSlots
        let nowLive = Set(channels.filter { liveSlots.contains($0.slot) }.map(\.id))
        if nowLive != live { live = nowLive }
        let micLive = liveSlots.contains(MixEngine.micSlot)

        let hasApps = channels.contains { !$0.isInput }
        let text: String
        if micBusy { text = "Waiting for the virtual microphone…" }
        else if !micError.isEmpty { text = "Virtual microphone: \(micError)" }
        else if let e = engine.lastError { text = e }
        else if perm != .granted, hasApps { text = "Needs permission to hear other apps." }
        else if bypass { text = "Bypassed. Apps play as normal." }
        else if wantsMic, micPerm != .authorized { text = "Needs permission to use the microphone." }
        else if channels.isEmpty, !sidetone { text = "Add an app or an input to start mixing." }
        else if connected == nil { text = "Output not connected. Apps play as normal." }
        else if sidetone, mic == nil { text = "No microphone found for sidetone." }
        else if !engine.isRunning { text = "Waiting for an app to make sound." }
        else {
            let n = nowLive.count
            var to = Self.clip(connected!.name)
            if let second { to += " and " + Self.clip(second.name) }
            else if secondOn { to += " (second output not connected)" }
            if micBus != nil { to += " + Submix Mic" }
            if n == 0 { text = "Sidetone from \(mic?.name ?? "mic") to \(to)." }
            else { text = "Mixing \(n) source\(n == 1 ? "" : "s")\(micLive ? " + sidetone" : "") to \(to)." }
        }
        if text != status { status = text }
    }

    private func readMeters() {
        var next: [Int: SIMD2<Float>] = [:]
        var active = false
        for slot in channels.map(\.slot) + [MixEngine.masterSlot, MixEngine.masterBSlot, MixEngine.micSlot, MixEngine.virtualSlot] {
            let (l, r) = engine.takePeak(slot: slot)
            let old = meters.levels[slot] ?? .zero
            let v = SIMD2(max(l, old.x * 0.82), max(r, old.y * 0.82))
            if v.x > 0.0001 || v.y > 0.0001 { next[slot] = v; active = true }
        }
        if active || !meters.levels.isEmpty { meters.levels = next }

        guard !fxOpen.isEmpty else { return }
        var activity: [String: SIMD3<Float>] = [:]
        for key in fxOpen {
            guard let slot = fxSlot(key) else { continue }
            let a = engine.fxActivity(slot: slot)
            activity[key] = SIMD3(a.reduction, a.gate, a.duck)
        }
        if activity != fxActivity.values { fxActivity.values = activity }
    }

    func shutdown() {
        timers.forEach { $0.invalidate() }
        engine.shutdown()
    }
}
