# WaveformQL

Replaces macOS's Quick Look preview for audio files (Finder → Space) with a SoundCloud-style waveform player,
a Spek-style spectrogram, and lossless format conversion (FLAC ↔ AIFF ↔ WAV, never from lossy sources).

## Layout

- `Sources/Extension/` – the Quick Look preview extension (`io.github.thomask.waveformql.preview`, sandboxed)
  - `PreviewViewController.swift` – layout, lifecycle, autoplay, convert buttons. Startup order is the priority
    order: completion handler at once, then file open + engine, tags, waveform, spectrogram (logs `@<ms since launch>`)
  - `Playback.swift` – one shared `AVAudioEngine` per process (only one preview plays; warm engine → ~15 ms start).
    Cold start: output unit + engine start run on a setup queue while Quick Look shows the window
  - `AudioSource.swift` – reader for the parallel analysis; FLAC gets its own frame index + per-thread decoder
  - `WaveformAnalyzer.swift` – RMS per bucket, parallel decode, cached in the extension's Caches/Waveforms
  - `Spectrogram.swift` – FFT analysis, half-linear/half-mel axis, cutoff detection, view (pre-scaled bitmaps)
  - `WaveformView.swift`, `Views.swift` (ScrubView base + ease-out animation, play button, artwork, palette)
  - `TrackInfo.swift` – tags/format via AudioToolbox + `Tags` (AVAsset can't read FLAC tags; last-resort artwork)
- `Sources/Converter/` – XPC service `io.github.thomask.waveformql.converter` (`WaveformPreview.appex/Contents/
  XPCServices/Converter.xpc`), unsandboxed: does the conversions, because the extension's sandbox can only read the
  previewed file. Embedded in the extension, so only the extension can reach it (no URL scheme, no launch rights);
  it lives and dies with the extension process. Protocol in `Sources/Shared/ConverterService.swift`. Its binary is
  also the test CLI: `WaveformQLConverter --convert <file> <flac|aiff|wav> [44100|48000]`.
  - `Converter.swift` – bit-exact copy via AVAudioFile; regular files only. Built in the user's private temp folder
    (tagging reopens it by path), source's permissions, then `renamex_np(RENAME_EXCL)` or, across volumes,
    `copyfile(COPYFILE_EXCL)` under the first free name: never overwrites or follows a planted link. With a sample
    rate: resampled copy (mastering quality, bit depth kept, max 24) for 88.2/96 kHz sources only: 44.1/48 kHz at
    16/24-bit plays on every CDJ (CDJ-850 onward); above 48 kHz needs an NXS2/3000. Core Audio refuses dither with
    Int32 output, so dither only for 16-bit
- `Sources/App/` – host app `io.github.thomask.waveformql` (LSUIElement): opened by hand it enables the extension
  (pluginkit, qlmanage -r), shows an alert and quits
- `Sources/Shared/Tags.swift` – FLAC Vorbis comments/PICTURE ↔ ID3v2.3 chunk (AIFF `ID3 `, WAV `id3 `), TXXX for
  unknown keys, TYER+TDAT for full dates; reads ID3v2.2–2.4 (unsync, extended header). Also MP3's leading ID3 tag
  (artwork). Used by the extension and the converter
- `Tools/art/` – draws the app icon and the disk image background: `swift Tools/art/main.swift` writes
  `Resources/AppIcon.icns`, `Resources/DMG-Background.tiff` (1x + 2x) and `docs/icon.png`; commit those
- `Tools/render/` – renders the preview to PNG without Quick Look (no autoplay)
- `Tools/check/` – decodes with `AudioSource` vs `AVAudioFile` (must be bit-identical) and prints the cutoff

## Commands

```sh
./build.sh                                   # build, sign (Apple Development), install to ~/Applications, register
./build.sh --release                         # universal DMG in build/ (not notarized), for GitHub releases. Signed
                                             # with the self-signed "WaveformQL" cert from ~/.config/waveformql/
                                             # (Tools/make-signing-identity.sh), via a throwaway keychain. The
                                             # window layout is set by scripting Finder (a window flashes; the
                                             # first time macOS asks to let the terminal control Finder); a
                                             # mounted "WaveformQL" disk must be ejected first
./render.sh <audio> <out.png> [progress] [hover]   # LIGHT=1 for light mode
./check.sh <audio>...                        # run after touching AudioSource.swift (a link to render.sh)
~/Applications/WaveformQL.app/Contents/PlugIns/WaveformPreview.appex/Contents/XPCServices/Converter.xpc/Contents/MacOS/WaveformQLConverter --convert <file> aiff
/usr/bin/log show --last 2m --style compact --predicate 'subsystem == "io.github.thomask.waveformql"'   # extension logs
qlmanage -p <file>                           # open a preview; autoplays only if its window is visible, and
                                             # qlmanage's window often opens behind the active app
```

`log` is a zsh builtin – use `/usr/bin/log`. After `build.sh`, the first `qlmanage -p` can still hit the old
registration; run it again. Cold-start test: `pkill -x WaveformPreview`, then preview a fresh copy of a file (the
extension's container cache can't be deleted from the shell; a new path means a new waveform cache key).

## Gotchas found the hard way

- Apple's FLAC encoder ignores bit-depth hints (`AVEncoderBitDepthHintKey` etc.) and uses the client sample
  format: feed Int16 for 16-bit sources, Int32 for 24-bit. It tops out at 24: 32-bit sources get no FLAC offer.
- For FLAC/ALAC, `mFormatFlags` is a bit-depth code (1=16, 3=24) – `kAudioFormatFlagIsFloat` (=1) only means
  float for LPCM. Use `kAudioFilePropertySourceBitDepth` (what `afinfo` shows) for bit depth.
- `AVAudioPlayer` takes ~400 ms to open a FLAC; `AVAudioFile` + `AVAudioPlayerNode` ~10 ms.
- Don't run slow work (AVAsset metadata ~300 ms) before calling the Quick Look completion handler.
- The spectrogram is pre-scaled to the view's pixel size in both colourings; a playhead move redraws only the strip
  it crossed. Don't scale the analysis image in `draw()`.
- QoS `.utility` runs on the efficiency cores: the spectrogram took 5× longer there. Analysis uses `.userInitiated`
  (it is sequential anyway); the audio itself renders on a realtime thread.
- FLAC seeking in AudioToolbox scans the file from the start (~250 ms for 8 min), per `AVAudioFile` instance. Setting
  `framePosition` is lazy: the scan happens in the player node's reader and then blocks the next `node.stop()`.
  Hence the second, pre-scanned instance for seeks (read the last frame to force the scan), and `FLACIndex` for
  the analysis.
- Quick Look holds every click in the preview for the double-click interval (~550 ms, or until release on a long
  press) before delivering mouseDown; mouse moves arrive in ~10 ms. `PressWatcher` (Views.swift) polls the button
  while the pointer is over a control and acts on the press itself, then drops the late event. Seek and audio were
  never the slow part (2–10 ms) – measure event delay with `ProcessInfo.systemUptime - event.timestamp` first.
- Quick Look reports a close only after its close animation (~1.2 s after Space). `CGEventSource.keyState` works in
  the sandbox (no Input Monitoring needed), so a fresh Space/Esc press while visible stops playback right away.
- Quick Look doesn't always send appear/disappear when switching tracks (seen: switching away from one 48 kHz WAV left
  its preview alive and on screen while the next preview autoplayed). Playback therefore follows window occlusion:
  only a visible preview autoplays, hidden pauses, shown again resumes. Jumping back and forth, Quick Look also
  re-shows previews it kept alive (no new preview, no appear) without hiding the one it covers, so a preview that
  becomes visible again takes playback back.
- The extension sandbox forbids Launch Services opens (`missing "(allow lsopen)"`), including
  `extensionContext.open`. Hence the embedded XPC service: a sandboxed extension may start its own unsandboxed
  service from `Contents/XPCServices` (tested in Quick Look with both the dev and the self-signed release build).
- AVAudioFile writes AIFF-C for `.aiff` unless the settings carry `AVAudioFileTypeKey: kAudioFileAIFFType`.
- Disk image window: Finder draws file names black in light mode and white in dark mode whatever the background,
  hence the mid-grey background. Finder's scripting deletes `.VolumeIcon.icns`, so build.sh adds it afterwards.
  Window bounds = 640×400 content + macOS 26's 32-point title bar; the background is 20 points taller for older
  macOS, whose title bar is 28.
- Apple's FLAC encoder (also `afconvert`) writes a broken 42-byte file for input shorter than one block (~0.1 s):
  use real-length test files.
- Music on SMB shares: `Data(contentsOf:options: .mappedIfSafe)` reads the WHOLE file on network volumes (use
  `.alwaysMapped`), and parallel analysis reads starve playback; analysis waits for playback and uses 2 threads there.
- A bare `AudioConverter` fails FLAC packets with paramErr (-50) whatever the output format; `AVAudioConverter`
  with the file's magic cookie decodes them bit-exactly.
- Verify conversions are bit-exact by decoding source and output with `AVAudioFile(commonFormat: .pcmFormatInt32)`
  and comparing samples; check bit depth with `afinfo`.
