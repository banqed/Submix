<img width="1156" height="938" alt="image" src="https://github.com/user-attachments/assets/2291193d-322c-4127-9d25-ccdf4e36a039" />


# Submix

A per-app audio mixer for macOS with a 1-bit classic-Mac look.
Same style as [AutoClicker](https://github.com/banqed/AutoClicker) and [Lookout](https://github.com/banqed/Lookout).

## How it works

Choose **Add Channel** to give an app, or a hardware input such as a mic, its own channel
strip, then set its level with the fader. Submix takes over the sound of every app you add,
sums them, and plays the mix to the device picked under **Output** (for example Bluetooth
headphones). Apps you haven't added play as normal.

- **Fader**: −48 to +6 dB, off at the bottom. Double-click for 0 dB.
- **Pan**, **Mute** and **Solo** per channel, plus a **Master** fader and mute.
- **Inputs**: a mic or line-in as a strip. **Mono** plays its first channel on both sides.
- **System Sounds**: also under Add Channel. It is every alert and notification sound on the
  Mac, the Messages chimes included, because macOS plays them all from one place.
- **Second output**: pick a second device and every strip gets **A** and **B** boxes, so a
  recorder or monitor can have its own mix with its own master.
- **Effects**: every strip and master has an **Effects** button that opens its own window with
  a noise gate, EQ, compressor, ducker (turn this channel down while another one plays), voice
  changer (pitch and robot), delay and reverb. The button turns black while any are on.
- **Virtual mic**: **Install…** adds a microphone called *Submix Mic* that other apps can pick.
  Tick **Mic** on a strip and that strip, effects and all, is what a call hears. **Mic Out**
  is its master. Installing asks for your password and restarts the Mac's audio for a moment.
- **Limiter** turns a mix that is too loud down smoothly instead of clipping it.
- **Sidetone** plays your own mic back to you, from the mic you pick, with a small meter.
- **Scenes**: type a name and Save to keep the whole setup, then recall it from the Scene menu.
- **Menu bar**: on by default. Closing the window tucks Submix into a menu bar icon, where it keeps mixing; click the icon for Show, Bypass, Mute Master, scenes and Quit. Untick it and closing the window quits.
- **Meters** show each channel after its fader, and the final mix.
- **Bypass** hands every app back to its normal output without quitting.
- Channels are remembered. An app that isn't running or isn't making sound shows as *silent*
  and is picked up again when it starts.

Quitting Submix puts everything back the way it was.

## Permission

macOS asks for **System Audio Recording** the first time you add an app, and for the
**Microphone** the first time you add an input or switch on sidetone. Submix only reads the
channels you add, and nothing is recorded or saved.

## Build

Requires the Xcode command line tools and macOS 14.2 or later. `build.sh` also compiles the
virtual mic driver in `Driver/` and puts it inside the app.

```sh
./build.sh
open Submix.app
```

## Font

The UI uses [ChicagoFLF](https://fontlibrary.org/font/chicagoflf) by Robin Casady,
which is in the public domain. See `Fonts/README.ChicagoFLF`.
