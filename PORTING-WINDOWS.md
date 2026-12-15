# Porting Submix to Windows

_Written 2026-12-15 against Submix v0.6.2 (macOS). Read `HANDOFF.md` first: it describes what the Mac app does and why. This file says what carries over, what has to be rebuilt, and in what order._

The Windows facts below come from memory, not from a test on a PC. Anything marked **check** must be confirmed on a real machine or in Microsoft's current docs before building on it.

## The short version

- The mixer, effects, fader law, scenes, settings and the look port directly. They are plain arithmetic and drawing.
- The audio plumbing does not port. Core Audio taps, the aggregate device and the HAL driver have no Windows twins, so the engine's input and output side is a rewrite on WASAPI.
- Two things the Mac gives for free are the hard part on Windows:
  1. **Silencing an app on its normal output while Submix plays it.** macOS does this with `mutedWhenTapped`. Windows per-app capture copies the audio and leaves the original playing.
  2. **The virtual microphone.** On Windows it needs a signed kernel driver, or someone else's.
- Do the two spikes in "Do these first" before writing any app code. Their results decide the design.

## What carries over unchanged

| Mac source | Carries over as |
|---|---|
| `Effects.swift` (`Effects`, `FXParams`, `SlotFX`) | The DSP, line for line: gate, EQ biquads, compressor, pitch shifter and ring modulator, delay, Freeverb, ducker. No Apple APIs in it. |
| `Model.swift` `Taper` | Fader law: linear in dB from −48 to +6, bottom 3% of travel is off, half-dB steps, snap to 0. |
| `Model.swift` `Channel`, `MixScene`, `FX` | The same JSON shapes, so a scene file could move between Mac and PC (channel IDs will differ). |
| `Engine.swift` `render` mixing loop | Per-slot state (14 floats: target and current gain for left, right, send A, send B, mic send; two peaks; mono mode; limiter gain), ramping across each buffer, the three buses, the limiter, the ±1 ceiling. |
| Slot layout | 32 strips, then Master A, Master B, sidetone, Mic Out. |
| `Views.swift`, `ClassicUI.swift`, `FXEditor.swift` | The layout and the 1-bit System 4 look, redrawn in the new toolkit. `IconCache.dither` (32×32, contrast stretch, outline, Atkinson dither) ports as is. |
| `Fonts/ChicagoFLF.ttf` | Loads on Windows as a private font. Its licence note is `Fonts/README.ChicagoFLF`. |

Keep the rule the callback already follows: no locks, no allocation, no logging on the audio thread; the UI writes gain targets and reads-and-clears peaks.

## What has to be rebuilt

| Mac piece | Windows replacement |
|---|---|
| `CATapDescription` per app | WASAPI **process loopback**: `ActivateAudioInterfaceAsync` on `VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK` with `AUDIOCLIENT_ACTIVATION_PARAMS`, mode `PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE`. Documented from Windows 10 build 20348; **check** the real minimum (Microsoft's ApplicationLoopback sample is the reference). |
| `muteBehavior = .mutedWhenTapped` | Nothing built in. See "Silencing the original". |
| Private aggregate device, one IO block | One WASAPI client per source and per output, each with its own clock. Needs ring buffers and drift correction. See "Engine shape". |
| `AppLookup` (helper process → owning app) | Mostly replaced by the process-tree mode: tapping the top process of an app includes its children (Chrome, Discord helpers). |
| Core Audio process list and listeners | `IAudioSessionManager2` and `IAudioSessionEnumerator` on each render endpoint give sessions with process IDs; `IAudioSessionNotification` reports new ones; `IMMNotificationClient` reports device changes. Group sessions by executable path to get "apps". |
| `CapturePermission` (private TCC calls) | Not needed for loopback. Microphone inputs obey Settings → Privacy → Microphone → "Let desktop apps access your microphone". |
| `Driver/SubmixMic.c` (HAL plug-in) | A virtual audio driver. See "Virtual microphone". |
| `VirtualMic.swift` (install through `osascript`) | A driver installer, or nothing if a third-party cable is used. |
| `UserDefaults` (`com.banqed.submix`) | One JSON file at `%APPDATA%\Submix\settings.json` with the same keys. |
| Status item, accessory mode | A notification-area (tray) icon through `Shell_NotifyIcon`; close hides the window. Windows 11 puts new tray icons in the overflow until the user pins them. |
| Channel ID = bundle ID | Channel ID = lower-cased executable path, or the package family name for Store apps. |
| Input ID = device UID | The endpoint ID string from `IMMDevice::GetId`. |
| `build.sh`, `Info.plist`, code signing | The new toolchain's build, plus an installer. Unsigned apps trigger SmartScreen warnings. |

## Do these first

### Spike 1: capture one app, and find out how to silence it

Write a console program that process-loopback-captures one app (Spotify playing) and writes a WAV. Then answer:

1. **Does the app still play through the speakers while captured?** Expected: yes.
2. **If its session is muted (`ISimpleAudioVolume::SetMute`), is the captured stream silent too?** This is the fork in the road. **Check**; I do not know the answer.
3. **If the app is moved to another output device, does the capture still get it?** Expected: yes, since the capture follows the process and not an endpoint.
4. Does it follow an app whose child processes come and go (start a second browser tab playing)?
5. What happens when the target process exits, and when it has not yet opened any audio?

### Spike 2: can Submix get a virtual device at all?

Install VB-CABLE (free, from VB-Audio) on the test PC. Confirm a tone rendered to "CABLE Input" arrives on "CABLE Output" and that Discord accepts "CABLE Output" as its microphone. That is the Windows stand-in for the Submix Mic driver until there is one of our own.

## Silencing the original

Whichever way works, it must keep the Mac version's promise: **quitting, crashing or bypassing never leaves an app silent.** On macOS the tap dies with the process. On Windows both methods below change state that outlives Submix, so the port needs an undo list.

**Method A: mute the app's session** (only if spike 1 question 2 says the capture still gets audio).
Call `SetMute(true)` on every session of the tapped app, and capture it by process. Simple, no driver. But Windows remembers a session's mute per app, so a crash leaves the app muted in the volume mixer until someone unmutes it.

**Method B: send the app to a silent device** (if muting kills the capture).
Set that app's output device to a virtual endpoint nobody listens to, and capture it by process. The per-app device setting is the one behind Settings → System → Sound → Volume mixer. There is no public API for it; EarTrumpet and SoundSwitch use the undocumented `IAudioPolicyConfig` interface, whose shape has changed between Windows releases. **Check** against EarTrumpet's current source. This method needs a virtual endpoint, so it depends on spike 2.

**The undo list, for both methods:**
- Before changing an app, write its process and prior state to `%APPDATA%\Submix\restore.json`. Remove the entry after restoring.
- Restore on Bypass, on removing a strip, on losing the output device, and on a normal quit.
- On launch, restore anything still in the file from a crashed run before doing anything else.
- Consider a tiny watchdog process that waits on the main process handle and restores if it dies.

## Virtual microphone

A Windows virtual audio device is a kernel driver, and 64-bit Windows only loads signed ones. Three routes:

| Route | Cost | Verdict |
|---|---|---|
| Require VB-CABLE | Free for the user; an extra install; it cannot be bundled without VB-Audio's permission | **Recommended for the first version.** Detect it, show "Install…" as a link to its download page when missing. |
| Own driver from Microsoft's SysVAD / Simple Audio Sample | An EV code-signing certificate and a Partner Center account for attestation signing; weeks of driver work | Later, if the port is going to other people. |
| Own driver, test-signed | Free, but the PC must run in test-signing mode | Only for the user's own machine. |

With VB-CABLE the mic bus is just a third output: render to "CABLE Input", and call apps pick "CABLE Output". Filter both out of the Main, Second, Add Channel and sidetone pickers, as the Mac version does with Submix Mic. If Method B also needs a silent device, that is a second cable (VB-Audio's A+B pack) or the same reason to write the driver.

## Engine shape

The Mac engine has one callback because the aggregate device puts everything on one clock. Windows has no such device, so:

- **The main output drives the mix.** One event-driven render thread on the main output's `IAudioClient` (registered with MMCSS as "Pro Audio") runs the existing mixing loop each period.
- **Every source gets a capture thread and a lock-free ring.** Process loopbacks, microphone inputs and the sidetone mic each push into a single-producer, single-consumer ring; the render thread pulls.
- **Drift.** Each source runs on its own clock, so rings slowly fill or drain. Watch the fill level and resample by a fraction of a percent to hold it near a target. Loopback streams of apps on the main output share its clock and barely drift; USB mics and a second output do.
- **Second output and mic bus** are extra render clients fed through rings from the mix thread, with the same drift handling.
- **Formats.** Ask for 32-bit float at the main output's mix rate everywhere (`AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM` with `SRC_DEFAULT_QUALITY`) so the DSP sees one rate.
- **Latency.** Shared-mode WASAPI runs 10 ms periods by default, and loopback packets arrive in 10 ms pieces, so expect roughly 20 to 40 ms through the mixer where the Mac adds none. For sidetone, open the mic and output with `IAudioClient3::InitializeSharedAudioStream` at the smallest period the driver offers. This replaces the Mac's 128-frame low-latency flag.
- **Silence.** A loopback stream delivers nothing while its app is silent. Treat an empty ring as silence, not as an underrun.
- **Changes while running.** Adding or removing a source only starts or stops its own thread, so the "in-place tap update" trick is not needed. Changing the main output restarts the render thread.
- **Device loss.** On `AUDCLNT_E_DEVICE_INVALIDATED`, tear that client down, restore the apps (undo list) if it was the main output, and retry on the 10-second rule the Mac engine uses.

## Features that change or may not survive

- **System Sounds channel.** On Windows system sounds are a special session (`IAudioSessionControl2::IsSystemSoundsSession`) with no ordinary process to tap. **Check** whether any process ID captures them; if not, drop the channel in the first version.
- **Store and sandboxed apps**, and apps running as administrator while Submix is not, may refuse capture. **Check** and show a clear status line.
- **Protected audio** (some DRM playback) is blanked in loopback.
- **Exclusive-mode apps** (some games and music players) bypass the Windows mixer and cannot be captured.
- **AirPods call-mode gotcha** exists on Windows too: using a Bluetooth headset's mic switches it to the low-quality hands-free profile.
- **Dock and accessory mode** have no meaning; the app is a window plus a tray icon. Keep "close hides to tray" as the default, matching v0.6.2, with the same checkbox to turn it off.

## Toolkit

**Recommended: Rust.** The `windows` crate reaches every WASAPI and COM call above, there is no garbage collector to stall the audio thread, the Swift DSP translates almost one to one, and there is already Rust on this machine (`~/Documents/dev/Graphics`). The UI is custom-drawn 1-bit pixels anyway, so draw it to a pixel buffer (`winit` + `softbuffer`, with `fontdue` or `ab_glyph` for ChicagoFLF) and scale by whole numbers. Tray icon through the `tray-icon` crate.

The alternative is C# with NAudio or CSCore and WPF: faster to a first window and good WASAPI wrappers, but the mix loop then lives under a garbage collector.

Suggested layout, mirroring the Mac files:

| File | Holds |
|---|---|
| `effects.rs` | Port of `Effects.swift` |
| `model.rs` | `Taper`, `Channel`, `MixScene`, `Mixer` (settings, sync loop, meters, scenes) |
| `engine.rs` | Render thread, mix loop, limiter, slot state |
| `wasapi.rs` | Device and session enumeration, process loopback, capture and render clients, rings, drift |
| `silence.rs` | Method A or B, and the undo list |
| `ui/` | Classic kit, strips, FX editor, dithered icons |
| `main.rs` | Window, tray icon, single-instance check |

## Order of work

1. Spikes 1 and 2. Write the answers into this file.
2. Engine with no UI: one app captured, silenced, mixed to the main output with a fader. Prove the undo list by killing the process mid-mix.
3. Port `Effects` and the `fxProbe` numeric checks from `MixEngine.fxProbe`; the same numbers should come out on both platforms.
4. Microphone inputs, sidetone, second output, drift correction.
5. Mic bus to VB-CABLE.
6. The window: strips, masters, Add Channel, scenes, FX editor.
7. Tray icon, close-to-tray, settings file, single instance.
8. Installer, and code signing if it leaves this PC.

## Decisions for the user

- **Virtual mic:** depend on VB-CABLE (recommended to start), or pay for driver signing.
- **Who is it for:** one PC, or other people's. That decides signing, the installer and the driver route.
- **Minimum Windows version:** Windows 11 only is simplest; Windows 10 depends on the process-loopback check.
- **Repo:** a `windows/` folder in `banqed/Submix`, or a separate repository.
