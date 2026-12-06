# Product

<!-- impeccable:product-schema 1 -->

## Platform

web (the project site in `docs/`, served by GitHub Pages; the product itself is a macOS app)

## Stack

Static HTML/CSS/JS in `docs/`, built on the design-taste-frontend kit (copied into `docs/assets/`), no build step.

## Users

DJs and lossless-music collectors on macOS. When they check tracks in Finder they want to see the track's shape at a
glance (where the breaks, drops and other important moments are) and whether a "lossless" file really is. Both groups
already know they want this; they need facts, not persuasion.

## Product Purpose

WaveformQL replaces macOS's Quick Look preview for audio files with a waveform you can click to seek, a spectrogram,
tags and artwork, and one-click lossless conversion between FLAC, AIFF and WAV. Free and open source (GPL-3.0).

## Positioning

What it shows, inside Finder's own preview: the waveform for a track's structure (click a drop, hear it), the
spectrogram for where a file's highs stop (a FLAC made from an MP3 or AAC has an empty band at the top), and
bit-exact conversion that keeps tags and artwork and never overwrites. Playing when the preview opens is not a
differentiator; do not lead with it.

## Operating Context

Finder, Quick Look, music folders on the Mac or on SMB network shares, USB sticks for Pioneer CDJs (older decks need
WAV/AIFF at 44.1 or 48 kHz).

## Capabilities and Constraints

- macOS 14 or later, Apple silicon and Intel; 2.9 MB disk image (v0.3).
- Not notarized: the app is self-signed, so macOS asks the user to allow it once per version (Open Anyway).
- The preview extension is sandboxed with read access to the previewed file and no network entitlement; conversion
  runs in an XPC service embedded in the extension, reachable only by it.
- Conversion: FLAC, AIFF, WAV, bit-exact, tags and artwork kept, never overwrites; FLAC holds at most 24-bit; MP3 and
  AAC are never converted. 88.2/96 kHz files also get a 44.1/48 kHz copy with their bit depth kept.
- Tags and artwork for FLAC, AIFF, WAV, MP3, M4A and CAF.
- The cutoff label ("Cutoff … typical of a lossy source", "likely upsampled"): since 2026-12-06 it compares the band
  below each candidate with everything above it. Tested on LAME 128/192/320/V0, Apple and ffmpeg AAC 128/256 and an
  upsampled 44.1→96 kHz file (all flagged), genuine 44.1/48 kHz files and a lone tone (none). Limits: an edge at
  20.5 kHz or above gets no verdict (a CD's own filter sits there too), and a 48 kHz master upsampled to 96 kHz with
  quiet highs isn't flagged.

## Brand Commitments

The app's own look: graphite grounds and the waveform orange #ff5500 (icon, disk image, preview). Plain, factual voice;
no marketing language. Copyright holder "thomask".

## Evidence on Hand

- `docs/screenshot.png`: the real preview (S.F.2, "Du Bist Wie Glas").
- `./render.sh <audio> <out.png> [progress]` renders the real preview of any file (used for the real-vs-fake pair).
- No testimonials, users, download counts or press: do not invent any.

## Product Principles

1. Show the real preview, not a mock-up of it.
2. Every claim is something a reader can check in the app or the source.
3. Say the limits plainly (not notarized, macOS only, what the cutoff label can't do).
