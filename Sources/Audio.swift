import AppKit
import CoreAudio
import AudioToolbox
import Accelerate

// MARK: - Debug log

let debugLogging = ProcessInfo.processInfo.environment["SUBMIX_DEBUG"] != nil
func dlog(_ s: @autoclosure () -> String) {
    if debugLogging { FileHandle.standardError.write((s() + "\n").data(using: .utf8)!) }
}

// MARK: - Core Audio property helpers

let systemObject = AudioObjectID(kAudioObjectSystemObject)
let aggregatePrefix = "submix-aggregate-"

func propertyAddress(_ selector: AudioObjectPropertySelector,
                     _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

enum CA {
    static func array<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, of: T.Type) -> [T] {
        var a = propertyAddress(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        let buf = UnsafeMutablePointer<T>.allocate(capacity: count)
        defer { buf.deallocate() }
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, buf) == noErr else { return [] }
        return Array(UnsafeBufferPointer(start: buf, count: Int(size) / MemoryLayout<T>.stride))
    }

    static func value<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, initial: T) -> T? {
        var a = propertyAddress(selector)
        var v = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(object, &a, 0, nil, &size, $0) }
        return status == noErr ? v : nil
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var a = propertyAddress(selector)
        var s: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &s) == noErr, let s else { return nil }
        return s.takeRetainedValue() as String
    }

    static func hasStreams(_ device: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Bool {
        var a = propertyAddress(kAudioDevicePropertyStreams, scope)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr && size > 0
    }
}

// MARK: - Devices

struct AudioDevice: Hashable {
    let id: AudioObjectID
    let uid: String
    let name: String
}

extension CA {
    /// Real devices with streams in the given direction (Submix's own aggregates are left out).
    static func devices(_ scope: AudioObjectPropertyScope) -> [AudioDevice] {
        array(systemObject, kAudioHardwarePropertyDevices, of: AudioObjectID.self).compactMap { id in
            guard hasStreams(id, scope),
                  let uid = string(id, kAudioDevicePropertyDeviceUID),
                  !uid.hasPrefix(aggregatePrefix) else { return nil }
            return AudioDevice(id: id, uid: uid, name: string(id, kAudioObjectPropertyName) ?? uid)
        }
    }

    static func outputDevices() -> [AudioDevice] { devices(kAudioObjectPropertyScopeOutput) }
    static func inputDevices() -> [AudioDevice] { devices(kAudioObjectPropertyScopeInput) }

    static func defaultOutputUID() -> String? {
        guard let id = value(systemObject, kAudioHardwarePropertyDefaultOutputDevice, initial: AudioObjectID(0)),
              id != kAudioObjectUnknown else { return nil }
        return string(id, kAudioDevicePropertyDeviceUID)
    }

    /// The system's current microphone.
    static func defaultInputUID() -> String? {
        guard let id = value(systemObject, kAudioHardwarePropertyDefaultInputDevice, initial: AudioObjectID(0)),
              id != kAudioObjectUnknown else { return nil }
        return string(id, kAudioDevicePropertyDeviceUID)
    }

    static func device(uid: String) -> AudioObjectID? {
        array(systemObject, kAudioHardwarePropertyDevices, of: AudioObjectID.self)
            .first { string($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    static func streamCount(_ device: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
        array(device, kAudioDevicePropertyStreams, scope, of: AudioObjectID.self).count
    }
}

// MARK: - Which app owns an audio process

/// Audio often comes from a helper (Discord's renderer, a browser's GPU process), so every
/// audio process is traced back to the app the user would recognise.
enum AppLookup {
    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    private static let responsible: ResponsibleFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(sym, to: ResponsibleFn.self)
    }()

    private static func parent(of pid: pid_t) -> pid_t {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return 0 }
        return pid_t(info.pbi_ppid)
    }

    static func owner(of pid: pid_t) -> NSRunningApplication? {
        let own = NSRunningApplication(processIdentifier: pid)
        if let own, own.activationPolicy == .regular { return own }
        if let r = responsible?(pid), r > 1, r != pid,
           let app = NSRunningApplication(processIdentifier: r), app.bundleIdentifier != nil { return app }
        var p = parent(of: pid)
        var hops = 0
        while p > 1, hops < 8 {
            if let app = NSRunningApplication(processIdentifier: p), app.activationPolicy == .regular { return app }
            p = parent(of: p)
            hops += 1
        }
        return own
    }
}

/// macOS plays alert, notification and interface sounds (the Messages chimes included) from one
/// background service, not from the app they belong to. It gets a channel of its own.
enum SystemSounds {
    static let id = "system:sounds"
    static let name = "System Sounds"
    static let process = "systemsoundserverd"
}

/// The audio processes belonging to one app.
struct AppAudio {
    var name: String
    var objects: [AudioObjectID]
    var playing: Bool
}

extension CA {
    /// Every process known to Core Audio, grouped by owning app's bundle ID.
    static func audioByApp() -> [String: AppAudio] {
        var out: [String: AppAudio] = [:]
        let me = getpid()
        for object in array(systemObject, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self) {
            guard let pid = value(object, kAudioProcessPropertyPID, initial: pid_t(0)), pid != me, pid > 0 else { continue }
            let key: String, name: String
            if string(object, kAudioProcessPropertyBundleID) == SystemSounds.process {
                (key, name) = (SystemSounds.id, SystemSounds.name)
            } else {
                guard let app = AppLookup.owner(of: pid), let id = app.bundleIdentifier,
                      app.processIdentifier != me else { continue }
                (key, name) = (id, app.localizedName ?? id)
            }
            let playing = (value(object, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0)) ?? 0) != 0
            var entry = out[key] ?? AppAudio(name: name, objects: [], playing: false)
            entry.objects.append(object)
            entry.playing = entry.playing || playing
            out[key] = entry
        }
        for key in out.keys { out[key]!.objects.sort() }
        return out
    }
}

// MARK: - System Audio Recording permission

/// There is no public call to ask whether system audio capture is allowed, and a denied tap
/// just delivers silence. This uses the TCC framework directly and assumes "granted" if that
/// ever stops working, so the app still runs.
enum CapturePermission {
    enum Status { case granted, denied, undetermined }

    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    private typealias PreflightFn = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias RequestFn = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    static var status: Status {
        guard let tcc, let sym = dlsym(tcc, "TCCAccessPreflight") else { return .granted }
        switch unsafeBitCast(sym, to: PreflightFn.self)(service, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .undetermined
        }
    }

    /// Shows the system prompt if the user hasn't decided yet.
    static func request(_ done: @escaping (Bool) -> Void) {
        guard let tcc, let sym = dlsym(tcc, "TCCAccessRequest") else { done(true); return }
        unsafeBitCast(sym, to: RequestFn.self)(service, nil) { ok in
            DispatchQueue.main.async { done(ok) }
        }
    }
}
