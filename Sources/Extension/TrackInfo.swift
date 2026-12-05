import AppKit
import AudioToolbox
import AVFoundation

struct TrackInfo {
    var title: String
    var artist: String?
    var album: String?
    var artwork: NSImage?
    var duration: TimeInterval = 0
    var details: [String] = []   // e.g. ["FLAC", "44.1 kHz", "16-bit"]
    /// "flac", "aiff" or "wav" when the file is integer lossless audio in one of those containers (conversion source).
    var losslessFormat: String?
    /// 44100 or 48000 for lossless mono/stereo files above 48 kHz, which CDJs before the NXS2 can't play: the exact
    /// half for 88.2/96 kHz. 44.1 and 48 kHz at 16 or 24 bits play on every CDJ, so those get no offer.
    var cdjRate: Double?

    /// Fast (a few ms): AudioToolbox reads FLAC Vorbis comments and ID3/iTunes/RIFF tags; AVAsset does not see FLAC tags.
    static func read(url: URL) -> TrackInfo {
        var info = TrackInfo(title: url.deletingPathExtension().lastPathComponent)
        let tagged = info.readAudioFile(url)
        if info.artwork == nil, let art = Tags.read(from: url).artwork {   // e.g. ID3 APIC in MP3, which AudioToolbox misses
            info.artwork = NSImage(data: art.data)
        }
        if !tagged && info.artist == nil { info.splitFilename() }
        info.title = info.title.trimmingCharacters(in: .whitespaces)
        return info
    }

    /// Slow (~300 ms): AVAsset, for artwork neither AudioToolbox nor our tag parser found. Run off the main thread.
    static func artworkFromAsset(url: URL) async -> NSImage? {
        guard let items = try? await AVURLAsset(url: url).load(.commonMetadata) else { return nil }
        for item in items where item.commonKey == .commonKeyArtwork {
            if let d = try? await item.load(.dataValue), let image = NSImage(data: d) { return image }
        }
        return nil
    }

    /// Returns true when the file had a title tag.
    private mutating func readAudioFile(_ url: URL) -> Bool {
        var fileID: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &fileID) == noErr, let fid = fileID else { return false }
        defer { AudioFileClose(fid) }

        var hasTitle = false
        var size = UInt32(MemoryLayout<Unmanaged<CFDictionary>?>.size)
        var dict: Unmanaged<CFDictionary>?
        if AudioFileGetProperty(fid, kAudioFilePropertyInfoDictionary, &size, &dict) == noErr,
           let tags = dict?.takeRetainedValue() as? [String: Any] {
            func tag(_ key: String) -> String? {
                guard let s = (tags[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
                return s
            }
            if let t = tag(kAFInfoDictionary_Title) { title = t; hasTitle = true }
            artist = tag(kAFInfoDictionary_Artist)
            album = tag(kAFInfoDictionary_Album)
        }

        size = UInt32(MemoryLayout<Unmanaged<CFData>?>.size)
        var art: Unmanaged<CFData>?
        if AudioFileGetProperty(fid, kAudioFilePropertyAlbumArtwork, &size, &art) == noErr, let data = art?.takeRetainedValue() {
            artwork = NSImage(data: data as Data)
        }

        var asbd = AudioStreamBasicDescription()
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        AudioFileGetProperty(fid, kAudioFilePropertyDataFormat, &size, &asbd)
        var bitRate: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        AudioFileGetProperty(fid, kAudioFilePropertyBitRate, &size, &bitRate)
        var sourceBits: Int32 = 0    // what `afinfo` calls "source bit depth"; negative means float
        size = UInt32(MemoryLayout<Int32>.size)
        AudioFileGetProperty(fid, kAudioFilePropertySourceBitDepth, &size, &sourceBits)
        var seconds: Float64 = 0
        size = UInt32(MemoryLayout<Float64>.size)
        AudioFileGetProperty(fid, kAudioFilePropertyEstimatedDuration, &size, &seconds)
        duration = seconds

        // For FLAC/ALAC mFormatFlags holds a bit-depth code, so the float flag only means float for PCM.
        let isFloat = sourceBits < 0 || (asbd.mFormatID == kAudioFormatLinearPCM && asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0)
        let ext = url.pathExtension.lowercased()
        details = Self.describe(asbd, sourceBits: sourceBits, isFloat: isFloat, bitRate: bitRate, ext: ext)
        switch (asbd.mFormatID, ext) {
        case (kAudioFormatFLAC, _): losslessFormat = "flac"
        case (kAudioFormatLinearPCM, "wav") where !isFloat: losslessFormat = "wav"
        case (kAudioFormatLinearPCM, "aif"), (kAudioFormatLinearPCM, "aiff"), (kAudioFormatLinearPCM, "aifc"):
            losslessFormat = isFloat ? nil : "aiff"
        default: losslessFormat = nil
        }
        if losslessFormat != nil, asbd.mChannelsPerFrame <= 2, asbd.mSampleRate > 48000 {
            cdjRate = asbd.mSampleRate.truncatingRemainder(dividingBy: 44100) == 0 ? 44100 : 48000
        }
        return hasTitle
    }

    /// Untagged files named "01. Artist - Title" get artist and title from the name.
    private mutating func splitFilename() {
        let name = title.replacingOccurrences(of: #"^\d{1,3}[\s.\-_]+"#, with: "", options: .regularExpression)
        guard let r = name.range(of: " - ") else { return }
        artist = String(name[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
        title = String(name[r.upperBound...])
    }

    private static func describe(_ f: AudioStreamBasicDescription, sourceBits: Int32, isFloat: Bool, bitRate: UInt32, ext: String) -> [String] {
        var parts: [String] = []
        let lossless = [kAudioFormatLinearPCM, kAudioFormatFLAC, kAudioFormatAppleLossless].contains(f.mFormatID)
        switch f.mFormatID {
        case kAudioFormatFLAC: parts.append("FLAC")
        case kAudioFormatAppleLossless: parts.append("ALAC")
        case kAudioFormatMPEGLayer3: parts.append("MP3")
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2: parts.append("AAC")
        default: parts.append(["wav": "WAV", "aif": "AIFF", "aiff": "AIFF", "aifc": "AIFF", "caf": "CAF"][ext] ?? ext.uppercased())
        }
        if f.mSampleRate > 0 {
            let k = f.mSampleRate / 1000
            parts.append(k == k.rounded() ? String(format: "%.0f kHz", k) : String(format: "%.1f kHz", k))
        }
        if lossless {
            let bits = sourceBits != 0 ? Int(abs(sourceBits)) : Int(f.mBitsPerChannel)
            if bits > 0 { parts.append(isFloat ? "\(bits)-bit float" : "\(bits)-bit") }
        } else if bitRate > 0 {
            parts.append("\(Int((Double(bitRate) / 1000).rounded())) kbps")
        }
        if f.mChannelsPerFrame == 1 { parts.append("Mono") }
        return parts
    }
}
