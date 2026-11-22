import Foundation

/// The "Submix Mic" virtual microphone: a small audio driver (Driver/SubmixMic.c) that ships
/// inside the app. Whatever Submix plays to it, other apps hear when they pick it as their mic.
/// Drivers live in a system folder, so installing and removing need an administrator password
/// and restart the Mac's audio service.
enum VirtualMic {
    static let uid = "SubmixMic_UID"
    static let name = "Submix Mic"
    private static let folder = "/Library/Audio/Plug-Ins/HAL"
    private static let installed = folder + "/SubmixMic.driver"

    static var bundled: String? {
        let path = Bundle.main.resourceURL?.appendingPathComponent("SubmixMic.driver").path
        return path.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
    }

    static var isOnDisk: Bool { FileManager.default.fileExists(atPath: installed) }

    /// Installs or removes the driver, showing the system's password prompt. `done` gets nil on
    /// success, an empty string if the user cancelled, or the error text.
    static func change(install: Bool, done: @escaping (String?) -> Void) {
        func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let restart = "(killall coreaudiod || launchctl kickstart -k system/com.apple.audio.coreaudiod)"
        var shell = "rm -rf \(quoted(installed))"
        if install {
            guard let source = bundled else {
                done("This copy of Submix has no driver inside it. Rebuild with build.sh.")
                return
            }
            shell += " && mkdir -p \(quoted(folder)) && cp -R \(quoted(source)) \(quoted(folder))/"
                + " && chown -R root:wheel \(quoted(installed)) && chmod -R go-w \(quoted(installed))"
        }
        shell += " && \(restart)"
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let prompt = install ? "Submix wants to install its virtual microphone." : "Submix wants to remove its virtual microphone."
        let script = "do shell script \"\(escaped)\" with prompt \"\(prompt)\" with administrator privileges"

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        let errors = Pipe()
        p.standardError = errors
        p.standardOutput = Pipe()
        p.terminationHandler = { p in
            let text = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                if p.terminationStatus == 0 { done(nil) }
                else if text.contains("-128") { done("") }
                else { done(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
        }
        do { try p.run() } catch { done(error.localizedDescription) }
    }
}
