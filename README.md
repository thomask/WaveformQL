<div align="center">

<img src="docs/icon.png" width="128" alt="">

# WaveformQL

**Press Space on a track in Finder and actually see what you're listening to.**

A Quick Look preview for audio files: a SoundCloud-style waveform, a spectrogram that exposes fake lossless files,
playback that starts the instant the panel opens, and one-click lossless conversion.

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-111?logo=apple)
![Universal](https://img.shields.io/badge/Apple%20silicon%20%2B%20Intel-universal-F26B1D)
![Swift](https://img.shields.io/badge/Swift-zero%20dependencies-F05138?logo=swift&logoColor=white)
![License: GPL v3](https://img.shields.io/badge/license-GPL--3.0-blue)

<img src="docs/screenshot.png" width="880" alt="WaveformQL previewing an AIFF in Finder: artwork, play button, waveform and spectrogram, two thirds played">

</div>

## What you get

- ▶️ **It just plays.** Audio starts as the panel opens and stops the moment you press Space again. Click anywhere
  in the waveform or spectrogram to jump there; it reacts on the press, without Quick Look's usual half-second click
  delay.
- 🌊 **A waveform you can read.** SoundCloud-style bars, the played part in orange. Cached, so reopening a track is
  instant.
- 🌈 **A spectrogram that tells the truth.** Spek-style, up to the highest frequency the file can hold. A "lossless" FLAC whose
  highs stop dead at 16–20 kHz was made from an MP3 or AAC, and WaveformQL marks the cutoff and says so.
- 🏷️ **Tags and artwork** for FLAC, AIFF, WAV, MP3, M4A and CAF.
- 🔁 **Convert in one click** between FLAC, AIFF and WAV: bit-exact (checked sample for sample), tags and artwork
  kept, never overwrites. Not offered for MP3 or AAC, because an MP3 inside a FLAC is still an MP3.
- 🎛️ **CDJ-ready.** 88.2/96 kHz files get a one-click 44.1/48 kHz copy (24-bit kept) for players that stop at
  48 kHz.
- 📡 **Happy on a NAS.** Works over SMB shares and reads only what it needs, so stepping through a folder stays quick.

## For DJs: what plays on a Pioneer CDJ

| Player | WAV / AIFF at 44.1–48 kHz, 16–24 bit | 88.2 / 96 kHz | FLAC / ALAC |
|---|:---:|:---:|:---:|
| CDJ-850, CDJ-2000NXS, XDJ-700, XDJ-1000 | ✅ | ❌ | ❌ |
| CDJ-2000NXS2, CDJ-3000 | ✅ | ✅ (USB/SD) | ✅ |

So for older decks: convert FLAC to AIFF (bit-exact, nothing lost), and bring anything above 48 kHz down with the
second row of buttons. Everything at 44.1 or 48 kHz plays as is. Sources: Pioneer's manuals, collected in
[this table](https://github.com/joeselway/Pioneer-DJ-File-Formats).

## Install

Needs macOS 14 or later, on Apple silicon or Intel.

1. **Download** `WaveformQL-<version>.dmg` from the [latest release](https://github.com/thomask/WaveformQL/releases/latest),
   open it and drag **WaveformQL** onto **Applications**.
2. **Open WaveformQL** from your Applications folder. macOS will say *"Apple could not verify WaveformQL is free of
   malware"*. Click **Done** (not Move to Trash).
3. Open **System Settings → Privacy & Security**, scroll down to *"WaveformQL was blocked to protect your Mac"* and
   click **Open Anyway**. Confirm with your password or Touch ID.
4. WaveformQL says *"WaveformQL is installed"*. That's it: select a track in Finder and press **Space**.

Why the warning? Apple only waves an app through if its developer pays for the Apple Developer Program and sends
each version to Apple to be checked. WaveformQL isn't checked that way (yet), so macOS asks you to OK it once. Steps
2 and 3 are needed again after installing a new version.

If Space still shows the old preview, turn WaveformQL on under System Settings → General → Login Items & Extensions
→ Quick Look. To uninstall, drag WaveformQL from Applications to the Bin.

### Build from source

Needs Apple's command line tools (`xcode-select --install`) and a free signing certificate (Xcode → Settings →
Accounts: add your Apple ID, then Manage Certificates → **+** → Apple Development).

```sh
git clone https://github.com/thomask/WaveformQL.git
cd WaveformQL
./build.sh             # builds, signs and installs to ~/Applications
./build.sh --release   # universal build packed into build/WaveformQL-<version>.dmg
```

Release builds are signed with a self-made "WaveformQL" certificate rather than a personal one: create it once with
`Tools/make-signing-identity.sh` (it's stored in `~/.config/waveformql/`; keep it, so updates count as the same app).

## Under the hood

Quick Look gives a preview very little time and a tight sandbox. A few things that make it feel instant:

- **Playback first, pictures later.** The audio engine warms up while Quick Look animates the panel open. The
  waveform and spectrogram are only computed once the music is already playing.
- **Its own FLAC indexer.** Apple's decoder seeks through a FLAC by reading it from the start. WaveformQL maps the
  frame headers itself and decodes in parallel: an 8-minute FLAC on a local disk is analysed in under 100 ms.
- **Clicks on the press.** Quick Look holds every click in a preview for about half a second, in case it turns into
  a double-click. WaveformQL watches the mouse button itself and seeks in 10–20 ms.
- **Converting without opening the sandbox.** The preview can only read the file you're looking at. Conversions run
  in a small helper inside the preview that only the preview can reach: no URL scheme or launch rights that a web page
  or another app could use.
- **No dependencies.** Plain Swift on Apple's own frameworks, built with `swiftc`. No Xcode project.

The full list of Quick Look and Core Audio quirks it works around is in [CLAUDE.md](CLAUDE.md).

## Development

```sh
./build.sh                                      # build, sign, install to ~/Applications, register the extension
./render.sh <audio> out.png [progress] [hover]  # render the preview to a PNG, no Quick Look needed
./check.sh <audio>...                           # check the FLAC decoder against Apple's, print the detected cutoff
                                                # (check.sh is a link to render.sh: the script's name picks the tool)
/usr/bin/log show --last 5m --style compact --predicate 'subsystem == "io.github.thomask.waveformql"'
```

The conversions also run from the command line, through the converter inside the extension:
`~/Applications/WaveformQL.app/Contents/PlugIns/WaveformPreview.appex/Contents/XPCServices/Converter.xpc/Contents/MacOS/WaveformQLConverter --convert <file> <flac|aiff|wav> [44100|48000]`

## Credits

The waveform is inspired by SoundCloud's player, the spectrogram by [Spek](https://www.spek.cc).

## License

Copyright (C) 2026 thomask

WaveformQL is free software: you can redistribute it and/or modify it under the terms of the GNU General Public
License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later
version. It is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; see [LICENSE](LICENSE).
