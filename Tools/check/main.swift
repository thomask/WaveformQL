import AVFoundation

// Dev check: AudioSource (our FLAC frame index + parallel decoder) must decode bit-identically to AVAudioFile,
// from any start position. usage: check <audio>...   (exit code 1 on a mismatch)
var failed = false
for path in CommandLine.arguments.dropFirst() {
    let url = URL(fileURLWithPath: path)
    let source = try AudioSource(url: url)
    let ref = try AVAudioFile(forReading: url)
    precondition(source.length == ref.length, "\(path): length \(source.length) vs \(ref.length)")
    for start in [0, 4095, source.length / 3, max(0, source.length - 10_000)] {
        let n: AVAudioFrameCount = 9000
        let a = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: n)!
        let b = AVAudioPCMBuffer(pcmFormat: ref.processingFormat, frameCapacity: n)!
        try source.reader(at: start).read(into: a, frameCount: n)
        ref.framePosition = start
        try ref.read(into: b, frameCount: n)
        var same = a.frameLength == b.frameLength
        for c in 0..<Int(a.format.channelCount) where same {
            same = memcmp(a.floatChannelData![c], b.floatChannelData![c], Int(a.frameLength) * 4) == 0
        }
        if !same { failed = true }
        print("\(same ? "ok  " : "FAIL") \(url.lastPathComponent) from frame \(start)")
    }
    let cutoff = try SpectrogramAnalyzer.analyze(url: url, cancel: CancelToken()).cutoff
    print("     cutoff: \(cutoff.map { String(format: "%.1f kHz", $0 / 1000) } ?? "none")")
}
exit(failed ? 1 : 0)
