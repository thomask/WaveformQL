import AVFoundation

struct ConversionError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum LosslessFormat: String {
    case flac, aiff, wav
}

/// Bit-exact conversion between FLAC, AIFF and WAV (integer PCM, same sample rate / bit depth / channels),
/// carrying tags and artwork across. Writes a new file next to the source; never overwrites.
enum Converter {
    /// `sampleRate`: resample to 44.1 or 48 kHz (88.2/96 kHz files don't play on CDJs before the NXS2), keeping the
    /// bit depth (at most 24). Otherwise a bit-exact copy.
    static func convert(_ path: URL, to target: LosslessFormat, sampleRate: Double? = nil) throws -> URL {
        let source = path.resolvingSymlinksInPath()
        guard (try? source.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
            throw ConversionError("Not a regular file")
        }
        let bits = try sourceBitDepth(source)
        if let sampleRate {
            guard sampleRate == 44100 || sampleRate == 48000 else { throw ConversionError("Can only resample to 44.1 or 48 kHz") }
            return try resample(source, as: target, rate: sampleRate, bits: min(bits, 24))
        }
        // Apple's FLAC encoder ignores bit-depth hints and takes the depth from the samples it's fed:
        // 16-bit sources go through as Int16, everything else as Int32 (24-bit comes out as 24-bit, 32 as 24).
        guard target != .flac || bits <= 24 else { throw ConversionError("FLAC can't hold \(bits)-bit audio") }
        let input = try AVAudioFile(forReading: source, commonFormat: bits <= 16 ? .pcmFormatInt16 : .pcmFormatInt32, interleaved: false)
        return try write(source, as: target, suffix: "") { temp in
            let output = try AVAudioFile(forWriting: temp, settings: settings(target, rate: input.fileFormat.sampleRate,
                                         channels: input.fileFormat.channelCount, bits: bits),
                                         commonFormat: input.processingFormat.commonFormat, interleaved: false)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 1 << 16) else {
                throw ConversionError("Could not allocate audio buffer")
            }
            while input.framePosition < input.length {
                try input.read(into: buffer)
                if buffer.frameLength == 0 { break }
                try output.write(from: buffer)
            }
        }   // `output` is closed (header finalized) here, before `write` adds the tags
    }

    /// Not bit-exact by nature: mastering-quality resampling in float, then dithered back to integer.
    private static func resample(_ source: URL, as target: LosslessFormat, rate: Double, bits: Int) throws -> URL {
        let input = try AVAudioFile(forReading: source)   // Float32: the resampler and dither work in float
        // Int32 samples make Apple's FLAC encoder write 24-bit (see `convert`); AVAudioFile keeps the top 24 for PCM.
        guard let out = AVAudioFormat(commonFormat: bits <= 16 ? .pcmFormatInt16 : .pcmFormatInt32, sampleRate: rate,
                                      channels: input.processingFormat.channelCount, interleaved: false),
              let converter = AVAudioConverter(from: input.processingFormat, to: out) else {
            throw ConversionError("Only mono and stereo files")
        }
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        converter.dither = bits <= 16   // inaudible at 24 bits, and Core Audio fails Int32 output with dither ('fmt?')
        let kHz = rate == 44100 ? "44.1" : "48"
        return try write(source, as: target, suffix: " (\(kHz) kHz)") { temp in
            let output = try AVAudioFile(forWriting: temp, settings: settings(target, rate: rate, channels: out.channelCount, bits: bits),
                                         commonFormat: out.commonFormat, interleaved: false)
            guard let inBuffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 1 << 15),
                  let outBuffer = AVAudioPCMBuffer(pcmFormat: out, frameCapacity: 1 << 15) else {
                throw ConversionError("Could not allocate audio buffer")
            }
            var readError: Error?
            while true {
                var error: NSError?
                let status = converter.convert(to: outBuffer, error: &error) { _, inputStatus in
                    do {
                        if input.framePosition < input.length { try input.read(into: inBuffer) } else { inBuffer.frameLength = 0 }
                    } catch { readError = error; inBuffer.frameLength = 0 }
                    // End of stream flushes the resampler's tail into the output.
                    inputStatus.pointee = inBuffer.frameLength > 0 ? .haveData : .endOfStream
                    return inBuffer.frameLength > 0 ? inBuffer : nil
                }
                if let e = readError ?? error ?? (status == .error ? ConversionError("Conversion failed") : nil) { throw e }
                if outBuffer.frameLength > 0 { try output.write(from: outBuffer) }
                if status == .endOfStream { break }
            }
        }
    }

    /// Builds the file in the user's private temp folder (adding the tags reopens it by path, which in a folder others
    /// can write to could be swapped for a link), with the source's permissions, then puts it next to the source under
    /// a name that doesn't exist yet: never overwrites, never follows a link planted there.
    private static func write(_ source: URL, as target: LosslessFormat, suffix: String, audio: (URL) throws -> Void) throws -> URL {
        let fm = FileManager.default
        // The file name extension picks the writer's container.
        let temp = fm.temporaryDirectory.appendingPathComponent("WaveformQL-\(UUID().uuidString).\(target.rawValue)")
        defer { try? fm.removeItem(at: temp) }
        try audio(temp)
        let tags = Tags.read(from: source)
        if !tags.isEmpty {
            switch target {
            case .flac: try FLACMetadata.write(tags, to: temp)
            case .aiff, .wav: try ChunkFile.appendID3(ID3.build(tags), to: temp)
            }
        }
        if let mode = try fm.attributesOfItem(atPath: source.path)[.posixPermissions] {
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: temp.path)
        }
        let base = source.deletingPathExtension().lastPathComponent + suffix
        var n = 1
        while true {
            let destination = source.deletingLastPathComponent()
                .appendingPathComponent(n == 1 ? base : "\(base) (\(n))").appendingPathExtension(target.rawValue)
            // Same volume: atomic rename. Otherwise a copy (keeps the permissions), removed again if it fails halfway.
            if renamex_np(temp.path, destination.path, UInt32(RENAME_EXCL)) == 0
                || errno == EXDEV && copyfile(temp.path, destination.path, nil,
                                              copyfile_flags_t(COPYFILE_DATA | COPYFILE_EXCL | COPYFILE_NOFOLLOW)) == 0 {
                return destination
            }
            let error = errno
            guard error == EEXIST else {
                unlink(destination.path)
                throw ConversionError("Couldn't save \(destination.lastPathComponent): \(String(cString: strerror(error)))")
            }
            n += 1   // taken: try "name (2)"
        }
    }

    private static func sourceBitDepth(_ url: URL) throws -> Int {
        var fileID: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &fileID) == noErr, let fid = fileID else {
            throw ConversionError("Can't open \(url.lastPathComponent)")
        }
        defer { AudioFileClose(fid) }
        let f = audioFileProperty(fid, kAudioFilePropertyDataFormat, AudioStreamBasicDescription())
        let sourceBits = audioFileProperty(fid, kAudioFilePropertySourceBitDepth, Int32(0))

        guard [kAudioFormatLinearPCM, kAudioFormatFLAC, kAudioFormatAppleLossless].contains(f.mFormatID) else {
            throw ConversionError("Lossy source; converting it would not make it lossless")
        }
        if isFloat(f, sourceBits: sourceBits) {
            throw ConversionError("32-bit float source; converting to integer would not be lossless")
        }
        if sourceBits > 0 { return Int(sourceBits) }
        if f.mBitsPerChannel > 0 { return Int(f.mBitsPerChannel) }
        return [1: 16, 2: 20, 3: 24, 4: 32][f.mFormatFlags] ?? 24
    }

    private static func settings(_ target: LosslessFormat, rate: Double, channels: AVAudioChannelCount, bits: Int) -> [String: Any] {
        var settings: [String: Any] = [AVSampleRateKey: rate, AVNumberOfChannelsKey: channels]
        switch target {
        case .flac:
            settings[AVFormatIDKey] = kAudioFormatFLAC
        case .aiff, .wav:
            settings[AVFormatIDKey] = kAudioFormatLinearPCM
            settings[AVLinearPCMBitDepthKey] = bits
            settings[AVLinearPCMIsFloatKey] = false
            settings[AVLinearPCMIsBigEndianKey] = target == .aiff
            settings[AVLinearPCMIsNonInterleaved] = false
            // Plain AIFF: by the extension alone AVAudioFile writes AIFF-C, which older CDJs don't list.
            if target == .aiff { settings[AVAudioFileTypeKey] = kAudioFileAIFFType }
        }
        return settings
    }
}
