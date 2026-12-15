import SwiftUI
import AppKit

private let travel: CGFloat = 156      // fader travel and meter height, in points
private let knobHeight: CGFloat = 13

struct ContentView: View {
    @ObservedObject var m: Mixer
    var onClose: () -> Void = { NSApp.terminate(nil) }

    var body: some View {
        ClassicWindowFrame("Submix", onClose: onClose) {
            VStack(alignment: .leading, spacing: 14) {
                if m.permission != .granted && m.channels.contains(where: { !$0.isInput }) {
                    Banner(text: "Submix needs System Audio Recording permission to hear other apps.") {
                        m.requestPermission()
                    }
                }
                if (m.sidetone || m.hasInputs) && (m.micPermission == .denied || m.micPermission == .restricted) {
                    Banner(text: "Submix needs Microphone permission for inputs and sidetone.") {
                        m.openMicrophoneSettings()
                    }
                }
                HStack(alignment: .top, spacing: 8) {
                    ForEach(m.channels) { c in
                        ChannelStrip(c: m.binding(c.id), live: m.live.contains(c.id), routing: m.routingOn,
                                     second: m.secondOn, micBus: m.micBusOn,
                                     meters: m.meters, effects: { FXWindows.shared.open(m, c.id) }) {
                            FXWindows.shared.close(m, c.id)
                            m.remove(c.id)
                        }
                    }
                    if m.channels.isEmpty {
                        Text("No channels yet.\nUse Add Channel\nto bring in an app\nor an input.")
                            .font(.geneva()).multilineTextAlignment(.center)
                            .frame(width: 150).frame(maxHeight: .infinity)
                            .overlay(Rectangle().strokeBorder(ink, style: StrokeStyle(lineWidth: 1, dash: [2, 2])))
                    }
                    Rectangle().fill(ink).frame(width: 1).padding(.horizontal, 3)
                    MasterStrip(title: m.routingOn ? "Master A" : "Master",
                                symbol: m.routingOn ? "a.square.fill" : "speaker.wave.2.fill",
                                db: $m.masterDb, muted: $m.masterMuted, slot: MixEngine.masterSlot, meters: m.meters,
                                fxOn: m.masterFX.anyOn) { FXWindows.shared.open(m, Mixer.masterKey) }
                    if m.micBusOn {
                        MasterStrip(title: "Mic Out", symbol: "m.square.fill", db: $m.micDb,
                                    muted: $m.micMuted, slot: MixEngine.virtualSlot, meters: m.meters,
                                    fxOn: m.micFX.anyOn) { FXWindows.shared.open(m, Mixer.micKey) }
                    }
                    if m.secondOn {
                        MasterStrip(title: "Master B", symbol: "b.square.fill", db: $m.masterBDb,
                                    muted: $m.masterBMuted, slot: MixEngine.masterBSlot, meters: m.meters,
                                    fxOn: m.masterBFX.anyOn) { FXWindows.shared.open(m, Mixer.masterBKey) }
                    }
                }

                ClassicGroup("Output") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            L("Main:")
                            ClassicPopup(options: m.outputOptions, title: m.outputTitle, selection: $m.outputUID)
                            Spacer(minLength: 0)
                            ClassicCheckbox(label: "Bypass", isOn: $m.bypass)
                        }
                        HStack(spacing: 10) {
                            L("Second:")
                            ClassicPopup(options: m.secondOptions, title: m.secondTitle, selection: $m.secondUID)
                                .help("A second output with its own mix. Each strip chooses A, B or both.")
                            Spacer(minLength: 0)
                            ClassicCheckbox(label: "Limiter", isOn: $m.limiter)
                                .help("Turns a mix that is too loud down smoothly instead of clipping it.")
                        }
                        HStack(spacing: 10) {
                            L("Virtual mic:")
                            if m.virtualMic != nil {
                                Text("tick Mic on a strip to send it").font(.geneva(10))
                                Spacer(minLength: 0)
                                Button("Remove…") { m.changeVirtualMic(install: false) }
                                    .buttonStyle(ClassicButtonStyle()).fixedSize().disabled(m.micBusy)
                            } else {
                                Text("not installed").font(.geneva(10))
                                Spacer(minLength: 0)
                                Button("Install…") { m.changeVirtualMic(install: true) }
                                    .buttonStyle(ClassicButtonStyle()).fixedSize().disabled(m.micBusy)
                                    .help("Adds a microphone called Submix Mic that other apps can pick. Asks for your password, restarts the Mac's audio for a moment and reopens Submix.")
                            }
                        }
                        HStack(spacing: 10) {
                            ClassicCheckbox(label: "Sidetone", isOn: $m.sidetone)
                                .help("Hear your own microphone in the main mix.")
                            Group {
                                ClassicPopup(options: m.micOptions, title: m.micTitle, selection: $m.sidetoneMic)
                                ClassicPopup(options: Mixer.sidetoneLevels, title: Taper.label, selection: $m.sidetoneDb)
                                BarMeter(slot: MixEngine.micSlot, meters: m.meters)
                            }
                            .opacity(m.sidetone ? 1 : 0.4)
                            Spacer(minLength: 0)
                        }
                        Text(m.status).font(.geneva(10)).lineLimit(1)
                    }
                }

                HStack(spacing: 10) {
                    AddChannelMenu(m: m)
                    SceneControls(m: m)
                    Spacer(minLength: 12)
                    ClassicCheckbox(label: "Menu bar", isOn: $m.menuBar)
                        .help("Keep mixing from the menu bar when this window is closed.")
                }
            }
            .fixedSize()
            .padding(16)
        }
    }
}

// MARK: - Strips

struct ChannelStrip: View {
    @Binding var c: Channel
    let live: Bool
    let routing: Bool               // more than one place to send to, so show the boxes
    let second: Bool
    let micBus: Bool
    let meters: Meters
    let effects: () -> Void
    let remove: () -> Void

    var body: some View {
        StripBox(title: c.short, trailing: {
            Button(action: remove) { Image(systemName: "xmark") }.buttonStyle(BoxButtonStyle())
        }) {
            if c.isInput {
                Image(systemName: "mic.fill").font(.system(size: 20)).frame(width: 32, height: 32)
            } else if c.id == SystemSounds.id {
                Image(systemName: "bell.fill").font(.system(size: 20)).frame(width: 32, height: 32)
            } else {
                DitheredIcon(bundleID: c.id)
            }
            FaderRow(db: $c.db, slot: c.slot, meters: meters)
            Text(live ? Taper.label(c.db) : "silent").font(.geneva(10))
            PanSlider(pan: $c.pan)
            FXButton(on: c.fx.anyOn, action: effects)
            VStack(alignment: .leading, spacing: 5) {
                ClassicCheckbox(label: "Mute", isOn: $c.muted)
                ClassicCheckbox(label: "Solo", isOn: $c.solo)
                if c.isInput {
                    ClassicCheckbox(label: "Mono", isOn: $c.mono)
                        .help("On: the first channel plays on both sides. Off: channels 1 and 2 as left and right.")
                }
                if routing {
                    HStack(spacing: 9) {
                        ClassicCheckbox(label: "A", isOn: $c.toA)
                        if second { ClassicCheckbox(label: "B", isOn: $c.toB) }
                    }
                    .help("Which outputs this channel plays to: A is the main output, B the second.")
                }
                if micBus {
                    ClassicCheckbox(label: "Mic", isOn: $c.toMic)
                        .help("Send this channel to the Submix Mic virtual microphone, for other apps to hear.")
                }
            }
        }
    }
}

struct MasterStrip: View {
    let title: String
    let symbol: String
    @Binding var db: Double
    @Binding var muted: Bool
    let slot: Int
    let meters: Meters
    let fxOn: Bool
    let effects: () -> Void

    var body: some View {
        StripBox(title: title, trailing: { EmptyView() }) {
            Image(systemName: symbol).font(.system(size: 20))
                .frame(width: 32, height: 32)
            FaderRow(db: $db, slot: slot, meters: meters)
            Text(Taper.label(db)).font(.geneva(10))
            Color.clear.frame(width: 1, height: PanSlider.height)
            FXButton(on: fxOn, action: effects)
            VStack(alignment: .leading, spacing: 5) {
                ClassicCheckbox(label: "Mute", isOn: $muted)
            }
        }
    }
}

/// Opens the strip's effects. Drawn inverted while any effect is switched on.
struct FXButton: View {
    let on: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("Effects").font(.chicago())
                .foregroundStyle(on ? paper : ink)
                .frame(width: 70, height: 17)
                .background(RoundedRectangle(cornerRadius: 5).fill(on ? ink : paper))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(ink, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(on ? "Effects are on. Click to edit." : "Gate, EQ, compressor, ducker, voice, delay and reverb.")
    }
}

/// A strip drawn as a small box with a header, like a mini window. Strips in a row stretch
/// to the tallest one.
struct StripBox<Trailing: View, Content: View>: View {
    let title: String
    @ViewBuilder let trailing: Trailing
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                Text(title).font(.chicago()).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                trailing
            }
            .padding(.horizontal, 5)
            .frame(height: 21)
            .overlay(alignment: .bottom) { Rectangle().fill(ink).frame(height: 1) }
            VStack(spacing: 7) { content }
                .padding(.vertical, 8)
        }
        .frame(width: 92)
        .frame(maxHeight: .infinity, alignment: .top)
        .overlay(Rectangle().strokeBorder(ink, lineWidth: 1))
    }
}

/// Left-right balance. Centre is sticky; double-click returns to it.
struct PanSlider: View {
    @Binding var pan: Double
    static let height: CGFloat = 11
    private let track: CGFloat = 50
    private let knob: CGFloat = 7

    var body: some View {
        HStack(spacing: 4) {
            Text("L").font(.geneva(9))
            ZStack(alignment: .leading) {
                Rectangle().fill(ink).frame(height: 1)
                Rectangle().fill(ink).frame(width: 1, height: 5).offset(x: (track - 1) / 2)
                Rectangle().fill(paper)
                    .overlay(Rectangle().strokeBorder(ink, lineWidth: 1))
                    .background(Rectangle().fill(ink).offset(x: 1, y: 1))
                    .frame(width: knob, height: Self.height)
                    .offset(x: ((pan + 1) / 2 * (track - knob)).rounded())
            }
            .frame(width: track, height: Self.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                let v = min(1, max(-1, (g.location.x - track / 2) / ((track - knob) / 2)))
                pan = abs(v) < 0.12 ? 0 : (v * 20).rounded() / 20
            })
            .simultaneousGesture(TapGesture(count: 2).onEnded { pan = 0 })
            Text("R").font(.geneva(9))
        }
        .help(pan == 0 ? "Pan: centre. Drag to move left or right."
                       : "Pan: \(Int((abs(pan) * 100).rounded()))% \(pan < 0 ? "left" : "right"). Double-click for centre.")
    }
}

// MARK: - Fader and meter

struct FaderRow: View {
    @Binding var db: Double
    let slot: Int
    let meters: Meters

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            Scale().frame(width: 20, height: travel + knobHeight)
            Fader(db: $db)
            Meter(slot: slot, meters: meters)
        }
    }
}

/// dB marks beside the fader.
struct Scale: View {
    private let marks: [Double] = [6, 0, -6, -12, -24, -36, -48]

    var body: some View {
        Canvas { ctx, size in
            for d in marks {
                let y = knobHeight / 2 + (1 - Taper.pos(of: d)) * travel
                let unity = d == 0
                ctx.fill(Path(CGRect(x: size.width - (unity ? 5 : 3), y: y.rounded(), width: unity ? 5 : 3, height: 1)),
                         with: .color(ink))
                ctx.draw(Text("\(Int(abs(d)))").font(.geneva(9)).foregroundColor(ink),
                         at: CGPoint(x: size.width - 7, y: y), anchor: .trailing)
            }
        }
    }
}

struct Fader: View {
    @Binding var db: Double
    private let width: CGFloat = 26

    var body: some View {
        let y = knobHeight / 2 + (1 - Taper.pos(of: db)) * travel
        ZStack(alignment: .top) {
            Rectangle().fill(paper)
                .overlay(Rectangle().strokeBorder(ink, lineWidth: 1))
                .frame(width: 5, height: travel + knobHeight)
            // Knob: a white cap with a drop shadow and a centre line.
            Rectangle().fill(paper)
                .overlay(Rectangle().strokeBorder(ink, lineWidth: 1))
                .overlay(Rectangle().fill(ink).frame(height: 1).padding(.horizontal, 3))
                .background(Rectangle().fill(ink).offset(x: 1, y: 1))
                .frame(width: width - 4, height: knobHeight)
                .offset(y: (y - knobHeight / 2).rounded())
        }
        .frame(width: width, height: travel + knobHeight, alignment: .top)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { g in
            let pos = 1 - (g.location.y - knobHeight / 2) / travel
            let v = Taper.db(at: min(1, max(0, pos)))
            db = abs(v) < 0.4 ? 0 : (v * 2).rounded() / 2      // half-dB steps, sticky at unity
        })
        .simultaneousGesture(TapGesture(count: 2).onEnded { db = 0 })
        .help("Drag to set level. Double-click for 0 dB.")
    }
}

/// Two segmented bars on the fader's scale. Anything above the 0 mark is clipping.
struct Meter: View {
    let slot: Int
    @ObservedObject var meters: Meters
    private let segment: CGFloat = 4       // 3 lit + 1 gap

    var body: some View {
        let level = meters.levels[slot] ?? .zero
        Canvas { ctx, size in
            let count = Int(travel / segment)
            for (i, v) in [level.x, level.y].enumerated() {
                let x = CGFloat(i) * 7
                ctx.stroke(Path(CGRect(x: x + 0.5, y: 0.5, width: 5, height: size.height - 1)), with: .color(ink), lineWidth: 1)
                let lit = Int((Taper.pos(ofLevel: v) * Double(count)).rounded(.down))
                guard lit > 0 else { continue }
                var p = Path()
                for s in 0..<min(lit, count) {
                    p.addRect(CGRect(x: x + 1, y: size.height - 1 - CGFloat(s + 1) * segment + 1, width: 4, height: segment - 1))
                }
                ctx.fill(p, with: .color(ink))
            }
        }
        .frame(width: 13, height: travel + 2)
    }
}

/// A small sideways meter, for sidetone.
struct BarMeter: View {
    let slot: Int
    @ObservedObject var meters: Meters

    var body: some View {
        let level = meters.levels[slot] ?? .zero
        LevelBar(fraction: Taper.pos(ofLevel: max(level.x, level.y)))
    }
}

/// A segmented bar filled from the left, 0 to 1.
struct LevelBar: View {
    let fraction: Double
    private let segment: CGFloat = 4
    private let count = 14

    var body: some View {
        Canvas { ctx, size in
            ctx.stroke(Path(CGRect(x: 0.5, y: 0.5, width: size.width - 1, height: size.height - 1)), with: .color(ink), lineWidth: 1)
            let lit = min(count, Int((max(0, fraction) * Double(count)).rounded(.down)))
            guard lit > 0 else { return }
            var p = Path()
            for s in 0..<lit {
                p.addRect(CGRect(x: 1 + CGFloat(s) * segment, y: 1, width: segment - 1, height: size.height - 2))
            }
            ctx.fill(p, with: .color(ink))
        }
        .frame(width: CGFloat(count) * segment + 1, height: 9)
    }
}

// MARK: - Add Channel

struct AddChannelMenu: View {
    @ObservedObject var m: Mixer

    var body: some View {
        Menu {
            Section("Apps") {
                if m.candidates.isEmpty { Text("No other apps are running") }
                ForEach(m.candidates) { c in
                    Button(c.playing ? "♪ \(c.name)" : c.name) { m.add(c) }
                }
            }
            Section("Inputs") {
                if m.inputCandidates.isEmpty { Text("No other inputs") }
                ForEach(m.inputCandidates, id: \.uid) { d in
                    Button(d.name) { m.add(input: d) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text("Add Channel").font(.chicago())
                Image(systemName: "arrowtriangle.down.fill").font(.system(size: 7))
            }
            .foregroundStyle(ink)
            .padding(.horizontal, 10)
            .frame(height: 20)
            .background(RoundedRectangle(cornerRadius: 6).fill(paper))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(ink, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

// MARK: - Scenes

/// Pick a scene to recall it. Save stores the current setup under the name in the field.
struct SceneControls: View {
    @ObservedObject var m: Mixer

    var body: some View {
        HStack(spacing: 6) {
            Menu {
                if m.scenes.isEmpty { Text("No saved scenes") }
                ForEach(m.scenes, id: \.name) { s in
                    Button(s.name) { m.recall(s.name) }
                }
            } label: {
                HStack(spacing: 6) {
                    Text("Scene").font(.chicago())
                    Image(systemName: "arrowtriangle.down.fill").font(.system(size: 7))
                }
                .foregroundStyle(ink)
                .padding(.horizontal, 6)
                .frame(height: 19)
                .background(paper)
                .overlay(Rectangle().strokeBorder(ink, lineWidth: 1))
                .background(Rectangle().fill(ink).offset(x: 1, y: 1))
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Recall a saved scene.")
            ClassicTextField(text: $m.sceneName, width: 96)
                .help("Scene name")
            Button("Save") { m.saveScene() }
                .buttonStyle(ClassicButtonStyle())
                .fixedSize()
                .disabled(m.sceneName.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Delete") { m.deleteScene() }
                .buttonStyle(ClassicButtonStyle())
                .fixedSize()
                .disabled(!m.scenes.contains { $0.name == m.sceneName })
        }
    }
}

// MARK: - 1-bit app icons

/// The app's icon, Atkinson-dithered down to a 32×32 black-and-white bitmap.
struct DitheredIcon: View {
    let bundleID: String

    var body: some View {
        Group {
            if let image = IconCache.icon(for: bundleID) {
                Image(decorative: image, scale: 1).interpolation(.none).resizable()
            } else {
                Rectangle().strokeBorder(ink, lineWidth: 1)
            }
        }
        .frame(width: 32, height: 32)
    }
}

@MainActor
enum IconCache {
    private static var cache: [String: CGImage] = [:]

    static func icon(for bundleID: String) -> CGImage? {
        if let hit = cache[bundleID] { return hit }
        let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        let source = app?.icon
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map { NSWorkspace.shared.icon(forFile: $0.path) }
        guard let source, let image = dither(source) else { return nil }
        cache[bundleID] = image
        return image
    }

    private static func dither(_ icon: NSImage) -> CGImage? {
        let n = 32
        var rgba = [UInt8](repeating: 0, count: n * n * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &rgba, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        var rect = CGRect(x: 0, y: 0, width: n, height: n)
        guard let cg = icon.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        ctx.draw(cg, in: CGRect(x: -3, y: -3, width: n + 6, height: n + 6))   // trim the icon's built-in margin

        // Luminance of the solid pixels, stretched to full range so pale icons keep their detail.
        var gray = [Float](repeating: 1, count: n * n)
        var solid = [Bool](repeating: false, count: n * n)
        var lo: Float = 1, hi: Float = 0
        for i in 0..<(n * n) {
            let a = Float(rgba[i * 4 + 3]) / 255
            guard a > 0.5 else { continue }
            solid[i] = true
            let l = (0.299 * Float(rgba[i * 4]) + 0.587 * Float(rgba[i * 4 + 1]) + 0.114 * Float(rgba[i * 4 + 2])) / 255 / a
            gray[i] = min(1, l)
            lo = min(lo, gray[i])
            hi = max(hi, gray[i])
        }
        let range = max(hi - lo, 0.05)
        for i in 0..<(n * n) where solid[i] {
            gray[i] = pow((gray[i] - lo) / range, 1.3)
        }
        // A black outline where the icon meets empty space, like a hand-drawn classic icon.
        for y in 0..<n {
            for x in 0..<n where solid[y * n + x] {
                let edge = x == 0 || y == 0 || x == n - 1 || y == n - 1
                    || !solid[y * n + x - 1] || !solid[y * n + x + 1] || !solid[(y - 1) * n + x] || !solid[(y + 1) * n + x]
                if edge { gray[y * n + x] = -1 }
            }
        }
        var bits = [UInt8](repeating: 255, count: n * n)
        for y in 0..<n {
            for x in 0..<n {
                let old = gray[y * n + x]
                if old < 0 { bits[y * n + x] = 0; continue }       // outline
                if !solid[y * n + x] { continue }                   // empty space stays white
                let new: Float = old < 0.5 ? 0 : 1
                bits[y * n + x] = new == 0 ? 0 : 255
                let e = (old - new) / 8
                for (dx, dy) in [(1, 0), (2, 0), (-1, 1), (0, 1), (1, 1), (0, 2)] {
                    let xx = x + dx, yy = y + dy
                    if xx >= 0, xx < n, yy < n, gray[yy * n + xx] >= 0 { gray[yy * n + xx] += e }
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(bits) as CFData) else { return nil }
        return CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: n,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
