import AVFoundation

struct ConversionError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum LosslessFormat: String, CaseIterable {
    case flac, aiff, wav
}

/// Bit-exact conversion between FLAC, AIFF and WAV (integer PCM, same sample rate / bit depth / channels),
/// carrying tags and artwork across. Writes a new file next to the source; never overwrites.
enum Converter {
    static func convert(_ source: URL, to target: LosslessFormat) throws -> URL {
        let bits = try sourceBitDepth(source)
        // Apple's FLAC encoder ignores bit-depth hints and takes the depth from the samples it's fed:
        // 16-bit sources go through as Int16, everything else as Int32 (24-bit comes out as 24-bit).
        let input = try AVAudioFile(forReading: source, commonFormat: bits <= 16 ? .pcmFormatInt16 : .pcmFormatInt32, interleaved: false)
        let destination = uniqueDestination(for: source, ext: target.rawValue)
        // Same folder (so the final move is atomic), hidden, with the real extension so the writer picks the right container.
        let temp = destination.deletingLastPathComponent()
            .appendingPathComponent(".waveformql-\(UUID().uuidString).\(target.rawValue)")
        do {
            try writeAudio(from: input, to: temp, target: target, bits: bits)
            let tags = Tags.read(from: source)
            if !tags.isEmpty {
                switch target {
                case .flac: try FLACMetadata.write(tags, to: temp)
                case .aiff, .wav: try ChunkFile.appendID3(ID3.build(tags), to: temp)
                }
            }
            try FileManager.default.moveItem(at: temp, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        return destination
    }

    private static func sourceBitDepth(_ url: URL) throws -> Int {
        var fileID: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &fileID) == noErr, let fid = fileID else {
            throw ConversionError("Can't open \(url.lastPathComponent)")
        }
        defer { AudioFileClose(fid) }
        var f = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        AudioFileGetProperty(fid, kAudioFilePropertyDataFormat, &size, &f)
        var sourceBits: Int32 = 0                       // `afinfo`'s "source bit depth"; negative = float
        size = UInt32(MemoryLayout<Int32>.size)
        AudioFileGetProperty(fid, kAudioFilePropertySourceBitDepth, &size, &sourceBits)

        guard [kAudioFormatLinearPCM, kAudioFormatFLAC, kAudioFormatAppleLossless].contains(f.mFormatID) else {
            throw ConversionError("Lossy source; converting it would not make it lossless")
        }
        // (For FLAC/ALAC mFormatFlags holds a bit-depth code, so the float flag only means float for PCM.)
        if sourceBits < 0 || (f.mFormatID == kAudioFormatLinearPCM && f.mFormatFlags & kAudioFormatFlagIsFloat != 0) {
            throw ConversionError("32-bit float source; converting to integer would not be lossless")
        }
        if sourceBits > 0 { return Int(sourceBits) }
        if f.mBitsPerChannel > 0 { return Int(f.mBitsPerChannel) }
        return [1: 16, 2: 20, 3: 24, 4: 32][f.mFormatFlags] ?? 24
    }

    private static func writeAudio(from input: AVAudioFile, to url: URL, target: LosslessFormat, bits: Int) throws {
        var settings: [String: Any] = [AVSampleRateKey: input.fileFormat.sampleRate,
                                       AVNumberOfChannelsKey: input.fileFormat.channelCount]
        switch target {
        case .flac:
            settings[AVFormatIDKey] = kAudioFormatFLAC
        case .aiff, .wav:
            settings[AVFormatIDKey] = kAudioFormatLinearPCM
            settings[AVLinearPCMBitDepthKey] = bits
            settings[AVLinearPCMIsFloatKey] = false
            settings[AVLinearPCMIsBigEndianKey] = target == .aiff
            settings[AVLinearPCMIsNonInterleaved] = false
        }
        let output = try AVAudioFile(forWriting: url, settings: settings, commonFormat: input.processingFormat.commonFormat, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 1 << 16) else {
            throw ConversionError("Could not allocate audio buffer")
        }
        input.framePosition = 0
        while input.framePosition < input.length {
            try input.read(into: buffer)
            if buffer.frameLength == 0 { break }
            try output.write(from: buffer)
        }
    }   // `output` is closed (header finalized) when it goes out of scope here

    private static func uniqueDestination(for source: URL, ext: String) -> URL {
        let dir = source.deletingLastPathComponent()
        let base = source.deletingPathExtension().lastPathComponent
        var url = dir.appendingPathComponent(base).appendingPathExtension(ext)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(base) (\(n))").appendingPathExtension(ext)
            n += 1
        }
        return url
    }
}
