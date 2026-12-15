# Submix: handoff notes

_Last updated 2026-12-15._

## What it is
A per-app audio mixer for macOS. Each app you add (Discord, Spotify, a browser) or hardware input (a mic, a line-in) gets a channel strip with a fader, pan, meter, Mute and Solo. Submix sums them and plays the mix to one output device, for example AirPods, and optionally a second mix (bus B) to a second device. Same 1-bit Mac System 4 look as AutoClicker, Lookout and Relabel (`~/Documents/dev/…`).

## Current state
- **v0.6.2** (set in `build.sh`), committed and pushed 2026-12-15: https://github.com/banqed/Submix (branch `main`, no tags or releases). The user sometimes edits the README on GitHub, so fetch and rebase before pushing.
- **v0.6.2 (2026-12-15):** menu bar mode is now **on by default** (`menuBar` unset reads as true), because the user asked for the close box to tuck Submix into the menu bar. The Menu bar checkbox still turns it off. Verified in a test copy with fresh settings: the sliders icon appears in the menu bar at launch, by screenshot. Not checked: clicking the close box in this build (hide was verified in v0.3.0 and that code is unchanged).
- **v0.6.1 (2026-12-15):** a **System Sounds** channel in Add Channel. The user asked for Messages; its chimes, like every alert and notification sound, are played by the `systemsoundserverd` daemon and not by the app, so they cannot be split per app. Verified in a test copy: a beep and a notification sound both showed on the strip's and the master's peaks, and the strip (bell icon, titled "Sounds") by screenshot. Not checked: a real incoming Messages chime, and by ear.
- v0.6.0 (2026-11-22) gave the virtual mic its own bus (a Mic box on each strip and a Mic Out master), so the second output is free again.
- v0.3.0 (2026-11-21) added: input strips, pan, a second output with per-strip A/B routing, the master limiter, a sidetone mic picker and meter, scenes, menu bar mode, and in-place tap updates.
- v0.4.0 (2026-11-21) added the effects: gate, EQ, compressor, ducker, voice changer, delay and reverb on every strip and both masters, with an editor window per strip. The user chose built-in effects over real VST/AU plugins or hosting third-party ones.
- v0.5.0 (2026-11-22) added the virtual microphone: the "Submix Mic" driver (`Driver/`), bundled in the app, with Install… and Remove… in the Output box.
- **The driver is installed on this Mac** (`/Library/Audio/Plug-Ins/HAL/SubmixMic.driver`, 2026-11-22, with the user's go-ahead), and it is fed by the mic bus.
- **Verified by Claude (v0.5.0):**
  - Driver loaded in a test program: properties, the clock, and 400 cycles of loopback across the ring's wrap with no mismatches; a region read twice is silent the second time.
  - Installed for real: macOS lists Submix Mic as a 2-in, 2-out virtual device. A quiet tone sent only to bus B came out of the mic's input at the same level for a separate reader, left only when panned left, steady over several seconds, and silent once the engine stopped. Nothing reached the speakers.
  - Output box row by screenshot in a test copy.
- **Verified by Claude (v0.6.0):** with the installed driver and a separate reader on Submix Mic: a tone sent to the mic bus only reached the mic and not bus A; sent to A only, the mic stayed silent; sent to both, both had it; the Mic Out fader at −6 dB halved the mic's level; with no strip sending, the driver was left out of the device. A test copy with v0.5 settings (Second = Submix Mic, a strip on B) came up with Second off and that strip on Mic.
- **Not yet verified (v0.6.0):** the window with the Mic box and Mic Out strip has not been seen (the screen was locked, so no screenshot).
- **Not yet verified (v0.5.0):** Discord (or any app) actually using Submix Mic; the Install… and Remove… buttons in the app (the install was run from a terminal with the same command); the automatic reopen afterwards.
- Commits use the `banqed` account with the GitHub no-reply email, set in this repo's local git config.
- **Sidetone:** the user tried it by ear and said it was fine (2026-11-21).
- **Verified by Claude (v0.3.0, engine harness with a quiet `afplay` tone):**
  - Taps added, removed, recreated for the same slot, and swapped between slots on the running device, with the right levels and buffer counts after each step and no rebuild.
  - A tap added in place while a mic input was running.
  - MacBook mic as an input strip gave real signal on its meter.
  - Second output (the HDMI display): one strip routed to A and one to B showed up only on its own master.
  - Limiter probe (no sound): a sine at 2.0 came out at the 0.891 ceiling, and the level recovered afterwards. With the limiter off the same sine clipped at 1.0.
- **Verified by Claude (v0.3.0, a test copy of the app with its own settings):** window layout with app strips, an input strip and both masters by screenshot; the menu bar item's menu; Hide (window gone, app leaves the Dock, mix still running); scene recall from the menu; Show.
- **Verified by Claude (v0.4.0 effects, silent numeric probe `MixEngine.fxProbe`):** EQ gains at spot frequencies (low cut, each band), compressor output level and its reduction meter, gate closing below threshold, delay echo timing and feedback level, reverb tail decaying and staying finite, pitch shift landing on the right frequency at +12, −12 and +7 semitones, robot modulation, ducker depth and recovery. All seven on cost about 0.3% of one core per strip.
- **Verified by Claude (v0.4.0, test copy):** the Effects button opens the editor; On boxes and a slider click change the settings, they are saved, the running engine keeps going, the strip's button inverts, and the close box closes the editor.
- **Not yet verified:** how any effect sounds; the ducker with a real trigger channel in the running app; effects on the masters; anything by ear in v0.3.0 (pan, limiter, second output, input strips); clicking in the window (Add Channel menu, faders, pan, Save and Delete scene); the permission prompts when launched with `open`; unplugging an output mid-mix; a multi-channel interface as input or output; real Discord + Spotify mixing by ear.

## Running it
```
./build.sh
open Submix.app
```
Same build approach as the other three (`swiftc` over `Sources/*.swift`, hand-written `Info.plist`, bundled ChicagoFLF, "Tyler Local Code Signing" identity with ad-hoc fallback). Needs macOS 14.2 or later for process taps.

Submix needs **System Audio Recording** permission (System Settings → Privacy & Security → Screen & System Audio Recording → System Audio Recording Only). The prompt appears the first time an app is added. `Info.plist` carries `NSAudioCaptureUsageDescription`.

`SUBMIX_DEBUG=1 ./Submix.app/Contents/MacOS/Submix` logs taps and stream formats to stderr and suppresses the permission prompt.

Settings are in `UserDefaults` (`com.banqed.submix`): `channels` and `scenes` (JSON), `masterFX`, `masterBFX` and `micFX` (JSON), `masterDb`, `masterBDb`, `micDb`, `outputUID`, `secondUID`, `limiter`, `sidetone`, `sidetoneDb`, `sidetoneMic`, `menuBar`, and the remembered device names `outputName`, `secondName`, `sidetoneMicName`.

To try things without touching the real settings, copy `Submix.app`, change its `CFBundleIdentifier`, re-sign it ad hoc and run it with `SUBMIX_DEBUG=1`. It then has its own defaults domain.

## Code layout (`Sources/`)
| File | What lives there |
|---|---|
| `ClassicUI.swift` | Shared UI kit from Relabel. One change here: `ClassicWindowFrame` takes an optional `onClose` |
| `Audio.swift` | Core Audio helpers (`CA`), `AppLookup` (audio process → owning app), `CapturePermission` |
| `Engine.swift` | `MixPlan`, `MixEngine` (aggregate device, taps, render callback, limiter) |
| `Effects.swift` | `FX` (settings as shown), `FXParams` and `SlotFX` (what the callback reads), `Effects` (the DSP) |
| `FXEditor.swift` | `FXWindows` (one editor window per strip), `FXEditor`, `ParamSlider` |
| `VirtualMic.swift` | Installing and removing the driver (admin prompt through `osascript`) |
| `Model.swift` | `Taper` (fader law), `Channel`, `MixScene`, `Mixer` (settings, sync loop, meters, scenes) |
| `Views.swift` | Strips, fader, pan, meters, scale, Add Channel menu, scene controls, `DitheredIcon` |
| `App.swift` | Window setup, menu bar item; `applicationWillTerminate` tears the engine down |

## How it works
- **Virtual microphone:** `Driver/SubmixMic.c` is a Core Audio server plug-in (one C file, no dependencies) that publishes one device, "Submix Mic" (UID `SubmixMic_UID`), fixed at 48 kHz stereo float. What is written to its output is stored in a ring at its sample time and read back by its input, then wiped, so the mic is silent when nothing plays into it. It can be the default input but never the default output. `build.sh` compiles it universal, puts `SubmixMic.driver` in the app's Resources and signs it. In Submix it is never offered as a device to pick: it is filtered out of the Main and Second popups, the Add Channel inputs and the sidetone mics. It is fed by its own bus, the mic bus: tick Mic on the strips that should go to it, and their effects (voice changer included) go with them.
- **Installing:** `VirtualMic.change` runs one shell line as administrator: copy the driver to `/Library/Audio/Plug-Ins/HAL`, make it root-owned, restart `coreaudiod`. Submix stops its engine first, and on success quits and reopens itself two seconds later, because the audio service restart cuts a running app off. Remove… is the same without the copy.
- **Taps:** one `CATapDescription(stereoMixdownOfProcesses:)` per app channel, private, with `muteBehavior = .mutedWhenTapped`. The app is silenced on its normal output only while Submix is reading it, so quitting, Bypass, or a missing output device hands every app straight back to normal playback.
- **One aggregate device:** the main output (main sub-device, clock source), the second output, the virtual mic, every input device (all drift-compensated) and every tap go into a private aggregate device. A single IO block reads all sources and writes both mixes, so there is no ring buffer and no extra latency beyond the device's own. Core Audio resamples everything to the main output's rate.
- **Buffer layout:** buffers arrive grouped by sub-device in list order (main output, second output, virtual mic, input devices sorted by UID), and a device used twice appears once. `startIO` adds up each device's stream counts to find where a device's buffers start. Taps are the last input buffers; where they begin is read back from the aggregate itself.
- **Plan:** `Mixer.sync()` builds a `MixPlan` (app taps, input devices, the two outputs, low-latency flag) and `MixEngine.apply` makes the graph match it. Equal plans do nothing. A failed attempt is retried after 10 seconds, not on every sync.
- **In-place tap updates:** when only the taps differ, `updateTaps` sets `kAudioAggregateDevicePropertyTapList` on the running aggregate and switches drift compensation on for the new sub-taps, so inputs and the other apps keep playing. If the device refuses, it falls back to a full rebuild. A change to outputs, inputs or the low-latency flag always rebuilds (a few ms of dropout).
- **Render callback** (`MixEngine.render`): only raw pointers, no locks or allocation. It reads a `RenderContext` through one pointer that is swapped whenever the layout changes; the old one is freed a second later. If the buffer count doesn't match the context (the device is mid-change), taps are skipped for that cycle.
- **Source path:** each source is laid out as plain left and right in a scratch buffer, run through its effects, then mixed into the buses with its gains.
- **Per-slot state** is 14 floats in one shared buffer: target and current gain for left, right, send A, send B and the mic send, two peaks, the mono mode, and (masters only) the limiter gain. The UI writes targets and reads-and-clears peaks. Everything ramps across each buffer.
- **Effects:** each slot (strips and both masters) has a fixed chain: gate, EQ, compressor, voice, delay, reverb, ducker. A strip's chain runs before its fader; a master's runs on the bus before the master fader and limiter. `Channel.fx` holds the settings in editor units; `Mixer.pushGains` converts them with `FX.params` and hands them to `MixEngine.setFX`, which allocates any buffer a newly enabled effect needs on the main thread and bumps a version number. The callback notices the version (or a new sample rate) and recomputes coefficients itself. Buffers are sized for up to 192 kHz and are never freed or resized.
  - *Gate:* opens in 2 ms, holds 80 ms, closes at the release time.
  - *EQ:* low cut (12 dB/oct), low shelf at 120 Hz, mid peak (Q 1) with a frequency, high shelf at 6 kHz. Cookbook biquads.
  - *Compressor:* feed-forward, peak-sensing, channels linked, with a reduction meter in the editor.
  - *Voice:* pitch shift from two crossfading read heads on a 45 ms delay (adds about 22 ms), plus a 70 Hz ring modulator for Robot. Presets set pitch and robot.
  - *Delay:* up to 1 s with feedback; changing the time glides like tape.
  - *Reverb:* Freeverb (8 combs and 4 allpasses per side).
  - *Ducker:* turns this strip down while the strip picked under "When … plays" is above the threshold. The trigger's level is read after its compressor and before its fader, so a muted or unrouted strip (your mic) still triggers. It reads the level from this cycle or the last, so it can react one buffer late.
- **Pan** is a balance law: centre is unity on both sides and panning turns the far side down.
- **Buses:** A is the main output, B the second, and the mic bus feeds the virtual microphone. Each strip's A, B and Mic boxes are its sends. The B box shows while a second output is chosen and the Mic box while the driver is installed; with neither, everything goes to A whatever the boxes say. Each bus has its own master slot (Master A, Master B, Mic Out), meter, effects and limiter. The driver is only added to the aggregate while some strip has Mic ticked, so ticking the first one or unticking the last rebuilds the device.
- **Limiter:** per bus, after the master fader. When the level would pass −1 dBFS the gain drops at once to hold it there, then recovers with a 150 ms time constant. There is no look-ahead, so no added delay. A hard ±1 ceiling follows, and is all that's left when the Limiter box is off. Master meters read before the limiter, so they still show overs.
- **System Sounds:** the channel ID `system:sounds` (`SystemSounds` in `Audio.swift`) taps the Core Audio process whose bundle ID is `systemsoundserverd`. `CA.audioByApp` files that process under this ID, and `Mixer.sync` always offers it in Add Channel, playing or not, since it only plays for a moment at a time.
- **Input strips:** channel IDs starting `input:` hold a device UID. The strip reads that device's first stream: Mono on plays channel 1 on both sides, Mono off plays channels 1 and 2 as left and right. Needs Microphone permission.
- **Sidetone:** an input source in its own slot (`micSlot`), from the mic picked beside the checkbox (or the system input), averaged to mono, sent to bus A only at the popup's level. While it's on, the IO buffer is 128 frames to keep the delay short. Bypass turns it off too.
- **Scenes:** a `MixScene` is the channel list with all strip settings, both master levels and the sidetone switch and level. Devices are not part of it. Recall replaces the strips; strips already up keep their engine slot so their audio isn't interrupted.
- **Menu bar mode:** with the Menu bar box ticked (the default since v0.6.2) a status item appears, and the close box hides the window and switches the app to an accessory (no Dock icon) instead of quitting. The item's menu has Show/Hide, Bypass, Mute Master, the scenes, the status line and Quit.
- **Helper processes:** Discord, Chrome and others play from helper processes. `AppLookup.owner` maps each Core Audio process to an app using the process itself if it's a regular app, then `responsibility_get_pid_responsible_for_pid` (private, looked up with `dlsym`), then the parent chain. A channel taps every process that maps to its bundle ID.
- **Sync:** `Mixer.sync()` runs on Core Audio listeners (process list, device list, default output and input) and a 2-second timer.
- **Permission:** `CapturePermission` calls `TCCAccessPreflight` / `TCCAccessRequest` in the private TCC framework for `kTCCServiceAudioCapture`, because there's no public way to ask. If the symbols disappear it reports "granted" and the app still works. Apps are only tapped when the status is granted, so an unanswered prompt can never leave an app muted.
- **Fader law:** linear in dB from −48 to +6, bottom 3% of travel is off, half-dB steps, snaps to 0. Double-click resets to 0 dB. Meters use the same scale and are post-fader; anything above the 0 mark is over full scale.
- **Icons:** each app icon is reduced to 32×32, contrast-stretched, outlined and Atkinson-dithered (`IconCache.dither`).

## Gotchas
- **AirPods at 24 kHz:** if the AirPods are also the system *input*, macOS puts them in call mode and everything sounds like a phone call. That is macOS, not Submix. Pick another mic (the Shure MV7) as input to get full quality.
- **Sidetone over Bluetooth:** AirPods add a noticeable delay, so your voice comes back as an echo, and using the AirPods mic forces 24 kHz call mode. Sidetone suits wired headphones. With speakers it feeds back.
- A process launched from a terminal counts as that terminal app (that's how the test tone was routed).
- When an app's set of audio processes changes (a new browser tab starts playing), its tap is recreated. That app can click; the others no longer do.
- For a call to hear the voice changer: add your real mic as an input strip, untick A and tick Mic on it, and choose Submix Mic as the microphone in the call app. The strip's Mute must be off.
- If Discord is a strip with Mic ticked while Discord listens to Submix Mic, the people on the call hear themselves back.
- After a rebuild the installed driver is the old one until Install… is run again (Remove… first is not needed).
- To remove the driver by hand: `sudo rm -rf /Library/Audio/Plug-Ins/HAL/SubmixMic.driver && sudo killall coreaudiod`.
- An input strip with speakers as the output feeds back, the same as sidetone.
- A strip with neither A nor B ticked is tapped but heard nowhere.
- Input strips only read the first stream's first two channels. A multi-channel interface has no channel picker yet.
- If the output device also has inputs (a USB interface), the aggregate opens them too, so the mic indicator may light. The audio isn't used.
- With the Menu bar box unticked, closing the window quits, like the other apps, which also stops the mixing.
- Running the binary directly from a terminal makes TCC judge the terminal, not Submix. Use `open Submix.app` to test the real permission flow.

## Ideas not done
- Other sample rates for the virtual mic (it is fixed at 48 kHz; Core Audio converts)
- More effects (chorus, distortion, de-esser), reordering the chain, effect presets, an EQ curve display
- Several ducker triggers per strip; effects on sidetone
- A channel picker for multi-channel inputs
- Sidetone to bus B, or more than two buses
- A gain-reduction light for the limiter
- A marker when the mixer has drifted from the recalled scene
