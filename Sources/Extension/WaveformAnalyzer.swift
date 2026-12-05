import AVFoundation
import Accelerate
import CryptoKit

final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

enum WaveformAnalyzer {
    /// Loudness buckets per track, independent of how wide the view is.
    static let resolution = 1800

    /// Loads levels (0...1) from cache or by decoding the file, then calls `completion` on the main queue.
    static func load(url: URL, cancel: CancelToken, completion: @escaping ([Float]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let t0 = CFAbsoluteTimeGetCurrent()
            var levels = WaveformCache.read(url)
            let source = levels == nil ? "analyzed" : "cache hit"
            if levels == nil {
                do {
                    levels = try analyze(url: url, cancel: cancel)
                    WaveformCache.write(levels!, for: url)
                } catch is CancellationError {
                    return
                } catch {
                    logger.error("waveform failed: \(error.localizedDescription, privacy: .public)")
                    return
                }
            }
            logger.notice("waveform \(source, privacy: .public) in \(CFAbsoluteTimeGetCurrent() - t0, format: .fixed(precision: 3), privacy: .public)s")
            DispatchQueue.main.async { completion(levels ?? []) }
        }
    }

    /// RMS loudness per bucket, normalized to the loudest bucket. Decodes segments of the file in parallel.
    static func analyze(url: URL, cancel: CancelToken) throws -> [Float] {
        let source = try AudioSource(url: url)
        let total = source.length
        guard total > 0 else { return [] }
        let perBucket = max(1, (total + Int64(resolution) - 1) / Int64(resolution))
        let buckets = Int((total + perBucket - 1) / perBucket)
        let segments = max(1, min(source.threads, buckets / 100))

        var levels = [Float](repeating: 0, count: buckets)
        let failure = FirstError()
        levels.withUnsafeMutableBufferPointer { out in
            let base = out.baseAddress!
            DispatchQueue.concurrentPerform(iterations: segments) { s in
                let range = (buckets * s / segments)..<(buckets * (s + 1) / segments)
                do {
                    let reader = try source.reader(at: Int64(range.lowerBound) * perBucket)
                    try readBuckets(reader, format: source.format, range, perBucket: AVAudioFrameCount(perBucket), into: base, cancel)
                } catch {
                    failure.set(error)
                }
            }
        }
        if cancel.isCancelled { throw CancellationError() }
        if let error = failure.error { throw error }

        let peak = levels.max() ?? 0
        if peak > 0 { levels = vDSP.divide(levels, peak) }
        return levels
    }

    private static func readBuckets(_ file: FrameReader, format: AVAudioFormat, _ range: Range<Int>, perBucket: AVAudioFrameCount,
                                    into out: UnsafeMutablePointer<Float>, _ cancel: CancelToken) throws {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: perBucket),
              let channels = buffer.floatChannelData else { return }
        let channelCount = Int(buffer.format.channelCount)
        for b in range {
            if cancel.isCancelled { throw CancellationError() }
            try file.read(into: buffer, frameCount: perBucket)
            let n = vDSP_Length(buffer.frameLength)
            if n == 0 { break }
            var sum: Float = 0
            for c in 0..<channelCount {
                var meanSquare: Float = 0
                vDSP_measqv(channels[c], 1, &meanSquare, n)
                sum += meanSquare
            }
            out[b] = (sum / Float(channelCount)).squareRoot()
        }
    }
}

final class FirstError: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?
    var error: Error? { lock.withLock { stored } }
    func set(_ e: Error) { lock.withLock { if stored == nil { stored = e } } }
}

/// Levels stored as one byte per bucket in the extension's Caches folder, keyed by path + size + mtime.
enum WaveformCache {
    private static let version = 1

    private static func file(for url: URL) -> URL? {
        guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
        let raw = "\(version)|\(url.path)|\(v.fileSize ?? 0)|\(v.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        let key = SHA256.hash(data: Data(raw.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Waveforms", isDirectory: true)
        return dir.appendingPathComponent(key)
    }

    static func read(_ url: URL) -> [Float]? {
        guard let f = file(for: url), let data = try? Data(contentsOf: f), !data.isEmpty else { return nil }
        return data.map { Float($0) / 255 }
    }

    static func write(_ levels: [Float], for url: URL) {
        guard let f = file(for: url), !levels.isEmpty else { return }
        try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(levels.map { UInt8((min(max($0, 0), 1) * 255).rounded()) }).write(to: f, options: .atomic)
    }
}
