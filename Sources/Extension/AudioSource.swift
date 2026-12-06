import AVFoundation
import AudioToolbox

/// Reads audio from any position, for the parallel waveform/spectrogram analysis.
///
/// FLAC gets special treatment: AudioToolbox finds frame boundaries by scanning from the start of the file on the
/// first seek (~230 ms for an 8-minute track, again in every AVAudioFile instance), which made "parallel" segments
/// mostly re-scan the same data. Here the frame index is built once (~20 ms) and each segment decodes its own frames.
final class AudioSource: @unchecked Sendable {
    let url: URL
    let format: AVAudioFormat        // Float32, deinterleaved
    /// Analysis threads: leave cores for the main thread and the playing track. Network volumes get 2: more parallel
    /// streams only fight over the link, and with the playback's own reads.
    let threads: Int
    let length: AVAudioFramePosition
    private let flac: FLACIndex?

    init(url: URL) throws {
        self.url = url
        let local = (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal ?? true
        threads = local ? max(1, min(ProcessInfo.processInfo.activeProcessorCount - 2, 8)) : 2
        // 3+ channels need a channel layout (the format is nil without one): those take the AVAudioFile path.
        if url.pathExtension.lowercased() == "flac", let index = FLACIndex(url: url),
           let f = AVAudioFormat(standardFormatWithSampleRate: index.asbd.mSampleRate,
                                 channels: AVAudioChannelCount(index.asbd.mChannelsPerFrame)) {
            flac = index
            length = index.totalFrames
            format = f
        } else {
            let file = try AVAudioFile(forReading: url)
            flac = nil
            length = file.length
            format = file.processingFormat
        }
    }

    /// A sequential reader starting at `frame`.
    func reader(at frame: AVAudioFramePosition) throws -> FrameReader {
        if let flac { return try FLACReader(index: flac, start: frame, format: format) }
        let file = try AVAudioFile(forReading: url)
        file.framePosition = frame
        return file
    }
}

protocol FrameReader {
    /// Fills `buffer` with up to `frameCount` frames; `buffer.frameLength == 0` at the end.
    func read(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws
}

extension AVAudioFile: FrameReader {}

// MARK: - FLAC

/// Byte offset and first sample of every FLAC frame, found by scanning for frame headers: sync code, header CRC-8,
/// the frame/sample number that continues the sequence, and the stream's constant fields (rate, sample size,
/// block size), which together make a false match inside audio data vanishingly unlikely.
final class FLACIndex: @unchecked Sendable {
    let mapped: NSData                // memory-mapped file (keeps `bytes` valid)
    let bytes: UnsafePointer<UInt8>
    let asbd: AudioStreamBasicDescription
    let cookie: Data
    let offsets: [Int]                // frame byte offsets + end sentinel
    let maxFrameBytes: Int
    let starts: [Int64]               // first sample of each frame + total sentinel
    var totalFrames: Int64 { starts.last ?? 0 }

    init?(url: URL) {
        guard let mapped = try? NSData(contentsOf: url, options: .alwaysMapped) else { return nil }
        let base = mapped.bytes.assumingMemoryBound(to: UInt8.self), count = mapped.length
        var fileID: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, kAudioFileFLACType, &fileID) == noErr, let fid = fileID else { return nil }
        defer { AudioFileClose(fid) }
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var cookieSize: UInt32 = 0
        guard AudioFileGetProperty(fid, kAudioFilePropertyDataFormat, &size, &asbd) == noErr,
              AudioFileGetPropertyInfo(fid, kAudioFilePropertyMagicCookieData, &cookieSize, nil) == noErr, cookieSize > 0
        else { return nil }
        var cookie = Data(count: Int(cookieSize))
        let status = cookie.withUnsafeMutableBytes { AudioFileGetProperty(fid, kAudioFilePropertyMagicCookieData, &cookieSize, $0.baseAddress!) }
        guard status == noErr, let audioStart = Self.audioOffset(base, count) else { return nil }

        let declared = Self.declaredSamples(base, count)
        let channels = Int(asbd.mChannelsPerFrame)
        var offsets: [Int] = [], starts: [Int64] = []
        var expectedSample: Int64 = 0, expectedFrame: Int64 = 0
        var first: (sync: UInt8, rate: UInt8, size: UInt8, blockSize: Int64)?
        let end = count - 18                                       // longest header + CRC
        var i = audioStart
        while i < end {
            guard let hit = memchr(base + i, 0xFF, end - i) else { break }
            let o = UnsafeRawPointer(hit).assumingMemoryBound(to: UInt8.self) - base
            i = o + 1
            let b1 = base[o + 1]
            guard b1 == 0xF8 || b1 == 0xF9,
                  let h = Self.header(base + o), Self.crc8(base + o, h.length) == base[o + h.length] else { continue }
            guard h.number == (b1 == 0xF9 ? expectedSample : expectedFrame) else { continue }
            let channelCode = Int(base[o + 3] >> 4)
            guard channelCode < 8 ? channelCode + 1 == channels : channelCode <= 10 && channels == 2 else { continue }
            if let f = first {
                guard b1 == f.sync, base[o + 2] & 0x0F == f.rate, base[o + 3] & 0x0E == f.size,
                      b1 == 0xF9 || h.blockSize == f.blockSize
                        || (h.blockSize < f.blockSize && (declared == 0 || expectedSample + h.blockSize == declared))
                else { continue }
            } else {
                guard o == audioStart else { return nil }   // the first frame follows the metadata directly
                first = (b1, base[o + 2] & 0x0F, base[o + 3] & 0x0E, h.blockSize)
            }
            offsets.append(o)
            starts.append(expectedSample)
            expectedSample += h.blockSize
            expectedFrame += 1
            i = o + h.length + 1
        }
        offsets.append(count)
        starts.append(expectedSample)
        // Lost sync (damaged file or unexpected layout): let AudioToolbox handle it.
        guard offsets.count > 1, declared == 0 || abs(expectedSample - declared) < 65536 else { return nil }
        self.mapped = mapped
        self.bytes = base
        var largest = 0
        for i in 0..<offsets.count - 1 { largest = max(largest, offsets[i + 1] - offsets[i]) }
        maxFrameBytes = largest
        self.asbd = asbd
        self.cookie = cookie
        self.offsets = offsets
        self.starts = starts
    }

    /// Index of the frame containing `sample`.
    func frame(containing sample: Int64) -> Int {
        var lo = 0, hi = starts.count - 2
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if starts[mid] <= sample { lo = mid } else { hi = mid - 1 }
        }
        return max(0, lo)
    }

    private static func audioOffset(_ d: UnsafePointer<UInt8>, _ count: Int) -> Int? {
        guard count > 8, d[0] == 0x66, d[1] == 0x4C, d[2] == 0x61, d[3] == 0x43 else { return nil }   // "fLaC"
        var pos = 4
        while pos + 4 <= count {
            let header = d[pos]
            pos += 4 + (Int(d[pos + 1]) << 16 | Int(d[pos + 2]) << 8 | Int(d[pos + 3]))
            if header & 0x80 != 0 { return pos }
        }
        return nil
    }

    /// Total samples from STREAMINFO (0 = unknown).
    private static func declaredSamples(_ d: UnsafePointer<UInt8>, _ count: Int) -> Int64 {
        guard count >= 8 + 18 else { return 0 }
        let p = 8 + 13   // STREAMINFO data starts at 8; total samples is the low 36 bits of bytes 13..17
        return Int64(d[p] & 0x0F) << 32 | Int64(d[p + 1]) << 24 | Int64(d[p + 2]) << 16 | Int64(d[p + 3]) << 8 | Int64(d[p + 4])
    }

    private static func header(_ p: UnsafePointer<UInt8>) -> (blockSize: Int64, number: Int64, length: Int)? {
        let blockCode = p[2] >> 4, rateCode = p[2] & 0x0F
        guard blockCode != 0, rateCode != 0x0F, p[3] >> 4 <= 10, (p[3] >> 1) & 0x07 != 3, p[3] & 1 == 0 else { return nil }
        // Frame or sample number, UTF-8 style
        var i = 4
        let first = p[i]
        var number: Int64, extra: Int
        switch first {
        case 0x00...0x7F: number = Int64(first); extra = 0
        case 0xC0...0xDF: number = Int64(first & 0x1F); extra = 1
        case 0xE0...0xEF: number = Int64(first & 0x0F); extra = 2
        case 0xF0...0xF7: number = Int64(first & 0x07); extra = 3
        case 0xF8...0xFB: number = Int64(first & 0x03); extra = 4
        case 0xFC...0xFD: number = Int64(first & 0x01); extra = 5
        case 0xFE: number = 0; extra = 6
        default: return nil
        }
        i += 1
        for _ in 0..<extra {
            guard p[i] & 0xC0 == 0x80 else { return nil }
            number = number << 6 | Int64(p[i] & 0x3F)
            i += 1
        }
        let blockSize: Int64
        switch blockCode {
        case 1: blockSize = 192
        case 2...5: blockSize = 576 << Int64(blockCode - 2)
        case 6: blockSize = Int64(p[i]) + 1; i += 1
        case 7: blockSize = (Int64(p[i]) << 8 | Int64(p[i + 1])) + 1; i += 2
        default: blockSize = 256 << Int64(blockCode - 8)
        }
        if rateCode == 12 { i += 1 } else if rateCode == 13 || rateCode == 14 { i += 2 }
        return (blockSize, number, i)
    }

    private static let crcTable: [UInt8] = (0..<256).map { n in
        var c = UInt8(n)
        for _ in 0..<8 { c = c & 0x80 != 0 ? (c << 1) ^ 0x07 : c << 1 }
        return c
    }

    private static func crc8(_ p: UnsafePointer<UInt8>, _ count: Int) -> UInt8 {
        var c: UInt8 = 0
        for i in 0..<count { c = crcTable[Int(c ^ p[i])] }
        return c
    }
}

/// Decodes consecutive FLAC frames with its own AVAudioConverter, so segments can run on separate threads.
/// (A bare AudioConverter fails with paramErr on these packets; AVAudioConverter sets the decoder up correctly.)
final class FLACReader: FrameReader {
    private static let packetsPerChunk = 16
    private let index: FLACIndex
    private let converter: AVAudioConverter
    private let packets: AVAudioCompressedBuffer
    private let staging: AVAudioPCMBuffer
    private var packet: Int
    private var stagingPos = 0
    private var skip: Int               // decoded frames before the requested start
    private var ended = false

    init(index: FLACIndex, start: Int64, format: AVAudioFormat) throws {
        var asbd = index.asbd
        guard let input = AVAudioFormat(streamDescription: &asbd), let converter = AVAudioConverter(from: input, to: format),
              let staging = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16384) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioConverterErr_FormatNotSupported))
        }
        converter.magicCookie = index.cookie
        self.index = index
        self.converter = converter
        self.staging = staging
        packets = AVAudioCompressedBuffer(format: input, packetCapacity: AVAudioPacketCount(Self.packetsPerChunk),
                                          maximumPacketSize: index.maxFrameBytes)
        packet = index.frame(containing: start)
        skip = Int(start - index.starts[packet])
    }

    func read(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws {
        let want = Int(min(frameCount, buffer.frameCapacity))
        let channels = Int(buffer.format.channelCount)
        var filled = 0
        while filled < want {
            if stagingPos >= Int(staging.frameLength) {
                if ended { break }
                try refill()
                continue
            }
            let n = min(want - filled, Int(staging.frameLength) - stagingPos)
            for c in 0..<channels {
                (buffer.floatChannelData![c] + filled).update(from: staging.floatChannelData![c] + stagingPos, count: n)
            }
            filled += n
            stagingPos += n
        }
        buffer.frameLength = AVAudioFrameCount(filled)
    }

    private func refill() throws {
        var error: NSError?
        let status = converter.convert(to: staging, error: &error) { [self] _, outStatus in
            let frameCount = index.offsets.count - 1
            guard packet < frameCount else {
                outStatus.pointee = .endOfStream
                return nil
            }
            var bytes = 0, n = 0
            while n < Self.packetsPerChunk && packet < frameCount {
                let start = index.offsets[packet], size = index.offsets[packet + 1] - start
                (packets.data + bytes).copyMemory(from: index.bytes + start, byteCount: size)
                packets.packetDescriptions![n] = AudioStreamPacketDescription(mStartOffset: Int64(bytes), mVariableFramesInPacket: 0,
                                                                              mDataByteSize: UInt32(size))
                bytes += size
                n += 1
                packet += 1
            }
            packets.packetCount = AVAudioPacketCount(n)
            packets.byteLength = UInt32(bytes)
            outStatus.pointee = .haveData
            return packets
        }
        if status == .error { throw error ?? NSError(domain: NSOSStatusErrorDomain, code: -1) }
        if status == .endOfStream || staging.frameLength == 0 { ended = true }
        let drop = min(skip, Int(staging.frameLength))
        skip -= drop
        stagingPos = drop
    }
}
