import SwiftUI
import AppKit

// MARK: - Editor windows

/// One effects window per strip, opened from the strip's Effects button.
@MainActor
final class FXWindows {
    static let shared = FXWindows()
    private var windows: [String: NSWindow] = [:]

    func open(_ m: Mixer, _ key: String) {
        if let w = windows[key] {
            w.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingView(rootView: FXEditor(m: m, key: key, activity: m.fxActivity) { [weak self] in
            self?.close(m, key)
        })
        host.sizingOptions = [.minSize, .maxSize]
        let w = ClassicWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        w.contentView = host
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.isReleasedWhenClosed = false
        w.center()
        let step = CGFloat(windows.count % 6) * 22           // each new editor a little down and right
        w.setFrameOrigin(NSPoint(x: w.frame.minX + 40 + step, y: w.frame.minY - 30 - step))
        w.makeKeyAndOrderFront(nil)
        windows[key] = w
        m.fxOpen.insert(key)
    }

    func close(_ m: Mixer, _ key: String) {
        windows[key]?.orderOut(nil)
        windows[key] = nil
        m.fxOpen.remove(key)
    }

    func closeAll(_ m: Mixer) {
        for key in Array(windows.keys) { close(m, key) }
    }
}

// MARK: - Editor

struct FXEditor: View {
    @ObservedObject var m: Mixer
    let key: String
    @ObservedObject var activity: FXActivity
    let onClose: () -> Void

    var body: some View {
        let fx = m.fxBinding(key)
        let now = activity.values[key] ?? SIMD3(0, 0, 1)
        let isMaster = key == Mixer.masterKey || key == Mixer.masterBKey
        ClassicWindowFrame("\(m.fxTitle(key) ?? "Removed") Effects", onClose: onClose) {
            HStack(alignment: .top, spacing: 14) {
                VStack(spacing: 16) {
                    FXSection("Gate", isOn: fx.gateOn, note: fx.wrappedValue.gateOn ? (now.y > 0.5 ? "open" : "closed") : "") {
                        ParamSlider("Threshold", fx.gateThreshold, -80...0, reset: -45, text: Fmt.db)
                        ParamSlider("Release", fx.gateRelease, 20...2000, log: true, reset: 200, text: Fmt.ms)
                    }
                    FXSection("EQ", isOn: fx.eqOn) {
                        ParamSlider("Low cut", fx.lowCut, 20...500, log: true, reset: 20) { $0 <= 20.5 ? "off" : Fmt.hz($0) }
                        ParamSlider("Low", fx.low, -15...15, step: 0.5, reset: 0, text: Fmt.gain)
                        ParamSlider("Mid", fx.mid, -15...15, step: 0.5, reset: 0, text: Fmt.gain)
                        ParamSlider("Mid freq", fx.midFreq, 200...8000, log: true, reset: 1000, text: Fmt.hz)
                        ParamSlider("High", fx.high, -15...15, step: 0.5, reset: 0, text: Fmt.gain)
                    }
                    FXSection("Compressor", isOn: fx.compOn) {
                        ParamSlider("Threshold", fx.compThreshold, -60...0, reset: -20, text: Fmt.db)
                        ParamSlider("Ratio", fx.ratio, 1...20, step: 0.5, reset: 4) { String(format: "%.1f:1", $0) }
                        ParamSlider("Attack", fx.attack, 1...200, log: true, reset: 10, text: Fmt.ms)
                        ParamSlider("Release", fx.release, 20...2000, log: true, reset: 150, text: Fmt.ms)
                        ParamSlider("Make-up", fx.makeup, 0...24, step: 0.5, reset: 0, text: Fmt.gain)
                        HStack(spacing: 6) {
                            Text("Reduction").font(.chicago()).frame(width: ParamSlider.labelWidth, alignment: .leading)
                            LevelBar(fraction: Double(now.x) / 20)
                            Text(now.x > 0.05 ? String(format: "-%.1f dB", now.x) : "").font(.geneva(10))
                        }
                    }
                }
                VStack(spacing: 16) {
                    if !isMaster {
                        FXSection("Ducker", isOn: fx.duckOn,
                                  note: fx.wrappedValue.duckOn && now.z < 0.97 ? "ducking" : "") {
                            HStack(spacing: 6) {
                                Text("When").font(.chicago()).frame(width: ParamSlider.labelWidth, alignment: .leading)
                                ClassicPopup(options: [""] + m.channels.map(\.id).filter { $0 != key },
                                             title: { id in id.isEmpty ? "Nothing" : (m.channels.first { $0.id == id }?.short ?? "Removed") },
                                             selection: fx.duckSource)
                                Text("plays").font(.chicago())
                            }
                            ParamSlider("Threshold", fx.duckThreshold, -70...0, reset: -40, text: Fmt.db)
                            ParamSlider("Amount", fx.duckAmount, -40...0, reset: -12, text: Fmt.db)
                            ParamSlider("Release", fx.duckRelease, 50...3000, log: true, reset: 500, text: Fmt.ms)
                        }
                    }
                    FXSection("Voice", isOn: fx.voiceOn) {
                        HStack(spacing: 6) {
                            Text("Preset").font(.chicago()).frame(width: ParamSlider.labelWidth, alignment: .leading)
                            ClassicPopup(options: ["Custom"] + FX.voicePresets.map(\.name), title: { $0 }, selection: preset(fx))
                        }
                        ParamSlider("Pitch", fx.pitch, -12...12, reset: 0) { $0 == 0 ? "0" : String(format: "%+.0f st", $0) }
                        ParamSlider("Robot", fx.robot, 0...100, step: 5, reset: 0, text: Fmt.percent)
                    }
                    FXSection("Delay", isOn: fx.delayOn) {
                        ParamSlider("Time", fx.delayTime, 20...1000, log: true, reset: 250, text: Fmt.ms)
                        ParamSlider("Feedback", fx.feedback, 0...90, step: 5, reset: 35, text: Fmt.percent)
                        ParamSlider("Mix", fx.delayMix, 0...100, step: 5, reset: 30, text: Fmt.percent)
                    }
                    FXSection("Reverb", isOn: fx.reverbOn) {
                        ParamSlider("Size", fx.size, 0...100, step: 5, reset: 50, text: Fmt.percent)
                        ParamSlider("Damping", fx.damping, 0...100, step: 5, reset: 50, text: Fmt.percent)
                        ParamSlider("Mix", fx.reverbMix, 0...100, step: 5, reset: 25, text: Fmt.percent)
                    }
                }
            }
            .fixedSize()
            .padding(16)
            .padding(.top, 4)
        }
    }

    /// Shows the preset the pitch and robot settings match, and applies one when picked.
    private func preset(_ fx: Binding<FX>) -> Binding<String> {
        Binding(
            get: {
                FX.voicePresets.first { $0.pitch == fx.wrappedValue.pitch && $0.robot == fx.wrappedValue.robot }?.name ?? "Custom"
            },
            set: { name in
                guard let p = FX.voicePresets.first(where: { $0.name == name }) else { return }
                fx.wrappedValue.pitch = p.pitch
                fx.wrappedValue.robot = p.robot
                fx.wrappedValue.voiceOn = true
            })
    }
}

/// One effect: a titled box with an On switch. The controls are greyed while it is off.
struct FXSection<Content: View>: View {
    let title: String
    @Binding var isOn: Bool
    let note: String
    let content: Content

    init(_ title: String, isOn: Binding<Bool>, note: String = "", @ViewBuilder content: () -> Content) {
        self.title = title
        _isOn = isOn
        self.note = note
        self.content = content()
    }

    var body: some View {
        ClassicGroup(title) {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    ClassicCheckbox(label: "On", isOn: $isOn)
                    Spacer()
                    Text(note).font(.geneva(10))
                }
                VStack(alignment: .leading, spacing: 7) { content }
                    .opacity(isOn ? 1 : 0.4)
            }
        }
        .frame(width: 292)
    }
}

/// A labelled sideways slider with its value written beside it. Double-click to reset.
struct ParamSlider: View {
    static let labelWidth: CGFloat = 76
    let label: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    var step: Float = 1
    var log = false
    let reset: Float
    let text: (Float) -> String
    private let track: CGFloat = 120
    private let knob: CGFloat = 7

    init(_ label: String, _ value: Binding<Float>, _ range: ClosedRange<Float>, step: Float = 1, log: Bool = false,
         reset: Float, text: @escaping (Float) -> String) {
        self.label = label
        _value = value
        self.range = range
        self.step = step
        self.log = log
        self.reset = reset
        self.text = text
    }

    private var position: CGFloat {
        let lo = range.lowerBound, hi = range.upperBound
        let v = min(hi, max(lo, value))
        return CGFloat(log ? Foundation.log(v / lo) / Foundation.log(hi / lo) : (v - lo) / (hi - lo))
    }

    private func set(_ pos: CGFloat) {
        let lo = range.lowerBound, hi = range.upperBound
        let t = Float(min(1, max(0, pos)))
        if log {
            let v = lo * pow(hi / lo, t)
            let unit: Float = v < 100 ? 1 : (v < 1000 ? 10 : 100)        // about two significant figures
            value = min(hi, max(lo, (v / unit).rounded() * unit))
        } else {
            value = min(hi, max(lo, ((lo + t * (hi - lo)) / step).rounded() * step))
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(label).font(.chicago()).frame(width: Self.labelWidth, alignment: .leading)
            ZStack(alignment: .leading) {
                Rectangle().fill(ink).frame(height: 1)
                Rectangle().fill(paper)
                    .overlay(Rectangle().strokeBorder(ink, lineWidth: 1))
                    .background(Rectangle().fill(ink).offset(x: 1, y: 1))
                    .frame(width: knob, height: 11)
                    .offset(x: (position * (track - knob)).rounded())
            }
            .frame(width: track, height: 11)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                set((g.location.x - knob / 2) / (track - knob))
            })
            .simultaneousGesture(TapGesture(count: 2).onEnded { value = reset })
            Text(text(value)).font(.geneva(10)).frame(width: 52, alignment: .trailing)
        }
    }
}

/// How values are written beside the sliders.
enum Fmt {
    static func db(_ v: Float) -> String { String(format: "%.0f dB", v) }
    static func gain(_ v: Float) -> String { v == 0 ? "0 dB" : String(format: "%+.1f dB", v) }
    static func ms(_ v: Float) -> String { v >= 1000 ? String(format: "%.1f s", v / 1000) : String(format: "%.0f ms", v) }
    static func hz(_ v: Float) -> String { v >= 1000 ? String(format: "%.1f kHz", v / 1000) : String(format: "%.0f Hz", v) }
    static func percent(_ v: Float) -> String { String(format: "%.0f%%", v) }
}
