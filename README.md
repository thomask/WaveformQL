# WaveformQL

Quick Look for audio files, done properly. Select a track in Finder, press Space, and get:

- **Instant playback** that starts as the panel opens; click anywhere in the waveform or spectrogram to jump
- **A SoundCloud-style waveform**, cached per file
- **A spectrogram** in the same style, with a cutoff detector that flags lossless files made from lossy sources
- **Tags and artwork** for FLAC, AIFF, WAV, MP3, M4A and CAF
- **Lossless conversion** between FLAC, AIFF and WAV: bit-exact, tags and artwork kept, never overwrites, and never
  offered for lossy sources (an MP3 turned into FLAC is still an MP3)

Works with files on network shares (SMB) too.

Requires macOS 14 or later on Apple silicon.

## Install

There's no signed download yet: build it from source (below).

## Build

Needs the Xcode command line tools and an "Apple Development" signing identity in your keychain (any Apple ID can
create one in Xcode → Settings → Accounts).

```sh
./build.sh   # builds, signs, installs to ~/Applications/WaveformQL.app and registers the Quick Look extension
```

Then select an audio file in Finder and press Space.

## Development

```sh
./render.sh <audio> out.png [progress] [hover]   # render the preview to a PNG, no Quick Look needed
./check.sh <audio>...                            # verify the FLAC decoder against Apple's, print detected cutoff
/usr/bin/log show --last 5m --style compact --predicate 'subsystem == "local.waveformql"'
```

Architecture, and the Quick Look and Core Audio quirks this works around, are described in [CLAUDE.md](CLAUDE.md).
