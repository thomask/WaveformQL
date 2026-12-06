import AVFoundation
import Accelerate
import AppKit

/// Frequency axis halfway between linear (lossy cutoffs at 16–20 kHz stay easy to read) and mel (room for the bass).
struct FrequencyScale {
    let nyquist: Double

    /// 0 = 0 Hz (bottom), 1 = Nyquist (top).
    func position(_ f: Double) -> Double { 0.5 * f / nyquist + 0.5 * mel(f) / mel(nyquist) }

    func frequency(at position: Double) -> Double {
        var lo = 0.0, hi = nyquist
        for _ in 0..<40 {
            let mid = (lo + hi) / 2
            if self.position(mid) < position { lo = mid } else { hi = mid }
        }
        return (lo + hi) / 2
    }

    private func mel(_ f: Double) -> Double { 2595 * log10(1 + f / 700) }
}

enum SpectrogramAnalyzer {
    static let fftSize = 4096          // 2048 bins (~10.8 Hz each at 44.1 kHz): detail for the stretched-out bass
    static let columns = 1000
    static let rows = 400
    static let windowsPerColumn = 8    // averaged power spectra per column
    static let rangeDB: Float = 90     // levels shown below the loudest cell; quieter is transparent

    struct Result {
        let intensity: CGImage         // 8-bit gray, columns × rows, top row = highest frequency
        let scale: FrequencyScale
        let cutoff: Double?            // Hz, see `cutoff(_:binHz:)`
    }

    static func load(url: URL, cancel: CancelToken, completion: @escaping (Result) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {   // .utility runs on the efficiency cores: 5x slower
            let t0 = CFAbsoluteTimeGetCurrent()
            do {
                let result = try analyze(url: url, cancel: cancel)
                logger.notice("spectrogram in \(CFAbsoluteTimeGetCurrent() - t0, format: .fixed(precision: 3), privacy: .public)s, cutoff \(Int(result.cutoff ?? 0), privacy: .public) Hz")
                DispatchQueue.main.async { completion(result) }
            } catch is CancellationError {
            } catch {
                logger.error("spectrogram failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    static func analyze(url: URL, cancel: CancelToken) throws -> Result {
        let source = try AudioSource(url: url)
        let total = Int(source.length)
        let half = fftSize / 2
        let binHz = source.format.sampleRate / Double(fftSize)
        let scale = FrequencyScale(nyquist: source.format.sampleRate / 2)
        let cols = max(1, min(columns, total / fftSize))
        let maxSlice = max(fftSize, (total + cols - 1) / cols)
        let segments = max(1, min(source.threads, cols / 20))
        // FFT bin range covered by each row (row 0 = bottom)
        let rowBins = (0..<rows).map { r in
            (lo: scale.frequency(at: Double(r) / Double(rows)) / binHz, hi: scale.frequency(at: Double(r + 1) / Double(rows)) / binHz)
        }

        var levels = [Float](repeating: -300, count: cols * rows)   // dB, row 0 = top
        var spectra = [Float](repeating: 0, count: segments * half) // power summed over each segment's columns
        let failure = FirstError()
        levels.withUnsafeMutableBufferPointer { out in
            spectra.withUnsafeMutableBufferPointer { sums in
                let (levelsBase, sumsBase) = (out.baseAddress!, sums.baseAddress!)
                DispatchQueue.concurrentPerform(iterations: segments) { s in
                    do {
                        let range = (cols * s / segments)..<(cols * (s + 1) / segments)
                        try renderColumns(source, range, total: total, cols: cols, maxSlice: maxSlice, rowBins: rowBins,
                                          into: levelsBase, spectrum: sumsBase + s * half, cancel)
                    } catch {
                        failure.set(error)
                    }
                }
            }
        }
        if cancel.isCancelled { throw CancellationError() }
        if let error = failure.error { throw error }

        // Contrast follows the track: the loudest cell is full intensity, rangeDB below it is nothing.
        let peak = vDSP.maximum(levels)
        let pixels = levels.map { UInt8((min(max(($0 - peak + rangeDB) / rangeDB, 0), 1) * 255).rounded()) }
        var spectrum = [Float](repeating: 0, count: half)
        for s in 0..<segments {
            for b in 0..<half { spectrum[b] += spectra[s * half + b] }
        }

        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: cols, height: rows, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: cols,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw CocoaError(.coderInvalidValue) }
        return Result(intensity: image, scale: scale, cutoff: cutoff(spectrum, binHz: binHz))
    }

    private static func renderColumns(_ source: AudioSource, _ range: Range<Int>, total: Int, cols: Int, maxSlice: Int,
                                      rowBins: [(lo: Double, hi: Double)], into out: UnsafeMutablePointer<Float>,
                                      spectrum: UnsafeMutablePointer<Float>, _ cancel: CancelToken) throws {
        guard !range.isEmpty else { return }
        let reader = try source.reader(at: AVAudioFramePosition(range.lowerBound * total / cols))
        let channelCount = Int(source.format.channelCount)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: AVAudioFrameCount(maxSlice)),
              let channels = buffer.floatChannelData else { return }

        let n = fftSize, half = n / 2
        let log2n = vDSP_Length(log2(Double(n)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return }
        defer { vDSP_destroy_fftsetup(setup) }
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: n, isHalfWindow: false)

        let mono = UnsafeMutablePointer<Float>.allocate(capacity: n)
        let real = UnsafeMutablePointer<Float>.allocate(capacity: half)
        let imag = UnsafeMutablePointer<Float>.allocate(capacity: half)
        let power = UnsafeMutablePointer<Float>.allocate(capacity: half)
        let acc = UnsafeMutablePointer<Float>.allocate(capacity: half)
        defer { [mono, real, imag, power, acc].forEach { $0.deallocate() } }
        var split = DSPSplitComplex(realp: real, imagp: imag)
        var channelScale = 1 / Float(channelCount)
        // A full-scale sine through a Hann window shows up as magnitude n/2 in vDSP's (2x-scaled) real FFT.
        let reference = Float(n / 2) * Float(n / 2)
        let rows = rowBins.count

        for c in range {
            if cancel.isCancelled { throw CancellationError() }
            let length = (c + 1) * total / cols - c * total / cols
            try reader.read(into: buffer, frameCount: AVAudioFrameCount(min(length, maxSlice)))
            let got = Int(buffer.frameLength)
            if got == 0 { break }

            let k = max(1, min(windowsPerColumn, got / n))
            vDSP_vclr(acc, 1, vDSP_Length(half))
            for w in 0..<k {
                let offset = k == 1 ? 0 : w * (got - n) / (k - 1)
                let count = min(n, got - offset)
                if count < n { vDSP_vclr(mono, 1, vDSP_Length(n)) }
                mono.update(from: channels[0] + offset, count: count)
                for ch in 1..<max(1, channelCount) {
                    vDSP_vadd(mono, 1, channels[ch] + offset, 1, mono, 1, vDSP_Length(count))
                }
                vDSP_vmul(mono, 1, window, 1, mono, 1, vDSP_Length(n))
                vDSP_vsmul(mono, 1, &channelScale, mono, 1, vDSP_Length(n))
                mono.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half)) }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, power, 1, vDSP_Length(half))
                vDSP_vadd(acc, 1, power, 1, acc, 1, vDSP_Length(half))
            }
            var norm = 1 / (Float(k) * reference)
            vDSP_vsmul(acc, 1, &norm, acc, 1, vDSP_Length(half))
            vDSP_vadd(spectrum, 1, acc, 1, spectrum, 1, vDSP_Length(half))

            for r in 0..<rows {
                let (lo, hi) = rowBins[r]
                var p: Float
                if hi - lo <= 1 {        // row narrower than a bin (bass): interpolate
                    let x = (lo + hi) / 2
                    let i = min(Int(x), half - 2)
                    let t = Float(x - Double(i))
                    p = acc[i] * (1 - t) + acc[i + 1] * t
                } else {                 // several bins per row (treble): keep the strongest, so tones stay visible
                    p = 0
                    for b in Int(lo)...min(Int(hi), half - 1) { p = max(p, acc[b]) }
                }
                out[(rows - 1 - r) * cols + c] = 10 * log10f(max(p, 1e-30))
            }
        }
    }

    /// Where the music stops, if the band above it is empty: the low-pass a lossy encoder leaves (MP3 128k ≈ 17 kHz,
    /// 320k ≈ 20 kHz, AAC's gentler slope included) or a lower sample rate's top in an upsampled file. Each candidate
    /// above 10 kHz compares the music just below it (median of 1.4 kHz) with the loudest 1 kHz stretch anywhere above
    /// it (each stretch by its median, so a lone tone doesn't count). The largest step of at least 20 dB wins, if the
    /// band above is near silent and the band below is music, not a test tone; the cutoff is where the slope crosses
    /// midway. Genuine files step 13-15 dB at their natural roll-off, transcodes 22 dB and more (MP3, AAC, 128k-320k).
    static func cutoff(_ power: [Float], binHz: Double) -> Double? {
        let n = power.count
        let raw = power.map { 10 * log10f(max($0, 1e-30)) }
        let db = (0..<n).map { i in
            let a = max(0, i - 2), b = min(n - 1, i + 2)
            return raw[a...b].reduce(0, +) / Float(b - a + 1)
        }
        func bin(_ hz: Double) -> Int { min(n - 1, Int(hz / binHz)) }
        func median(_ range: Range<Int>) -> Float { db[range].sorted()[range.count / 2] }
        let nyquist = Double(n) * binHz
        // CD rates: below the file's own anti-alias filter (20.5-22 kHz). Higher rates: up to a 48 kHz source's top.
        let first = bin(10_000), last = bin(nyquist <= 24_000 ? min(20_400, nyquist - 1200) : 26_000)
        let stride = max(1, bin(50)), width = bin(1000)
        guard first - bin(1500) > bin(200), first < last, last + bin(100) + width < n else { return nil }
        let body = db[bin(200)..<first].max()!

        let starts = Array(Swift.stride(from: first, to: n - width, by: stride))
        var loudest = starts.map { median($0..<($0 + width)) }             // then: the loudest at or above each start
        for i in loudest.indices.dropLast().reversed() { loudest[i] = max(loudest[i], loudest[i + 1]) }

        var best: (bin: Int, below: Float, above: Float)?
        for b in Swift.stride(from: first, through: last, by: stride) {
            let k = (b + bin(100) - first + stride - 1) / stride
            guard k < loudest.count else { break }
            let below = median((b - bin(1500))..<(b - bin(100))), above = loudest[k]
            guard below >= body - 80, above <= body - 50, below - above >= max(20, best.map { $0.below - $0.above } ?? 0)
            else { continue }
            best = (b, below, above)
        }
        guard let best else { return nil }
        let mid = (best.below + best.above) / 2
        var edge = best.bin
        if db[edge] >= mid {
            while edge < n - 1, db[edge] >= mid { edge += 1 }
        } else {
            while edge > first, db[edge - 1] < mid { edge -= 1 }
        }
        return Double(edge) * binHz
    }
}

/// Spectrogram in the waveform's style: grey intensity on a glass panel, orange up to the playhead, the same hover preview.
final class SpectrogramView: ScrubView {
    var result: SpectrogramAnalyzer.Result? {
        didSet {
            colored = nil
            if oldValue == nil, result != nil { animate(0.6) { [weak self] in self?.revealed = $0 } }
            needsDisplay = true
            positionsChanged()
        }
    }
    /// Lossless file: a lossy-looking cutoff gets flagged.
    var isLossless = false { didSet { needsDisplay = true } }

    private let playhead = LineView()
    private let hoverLine = LineView()
    /// The spectrogram scaled to the view's pixel size in both colourings, so a redraw is a clipped 1:1 copy:
    /// cheap enough to recolour the strip the playhead moved over, 30 times a second.
    private var colored: (rest: CGImage, played: CGImage, size: CGSize)?
    private var revealed: CGFloat = 1
    private var drawnPlay: CGFloat = 0
    private var drawnHover: CGFloat?

    override init(frame: NSRect) {
        super.init(frame: frame)
        playhead.color = NSColor.labelColor.withAlphaComponent(0.85)
        hoverLine.color = NSColor.labelColor.withAlphaComponent(0.4)
        addSubview(hoverLine)
        addSubview(playhead)
    }
    required init?(coder: NSCoder) { fatalError() }

    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    override func positionsChanged() {
        playhead.isHidden = result == nil || progress <= 0
        playhead.frame = lineFrame(progress)
        hoverLine.isHidden = result == nil || hoverFraction == nil
        hoverLine.frame = lineFrame(hoverFraction ?? 0)
        guard result != nil else { return }
        // Colouring changes only between the old and new playhead, and between the old and new hover edge.
        let p = CGFloat(progress) * bounds.width
        let h = hoverFraction.map { CGFloat($0) * bounds.width }
        invalidate(drawnPlay, p)
        invalidate(drawnHover ?? drawnPlay, h ?? p)
        drawnPlay = p
        drawnHover = h
    }

    private func invalidate(_ a: CGFloat, _ b: CGFloat) {
        guard a != b else { return }
        setNeedsDisplay(NSRect(x: min(a, b) - 2, y: 0, width: abs(a - b) + 4, height: bounds.height))
    }

    override func layout() {
        super.layout()
        positionsChanged()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        colored = nil
        needsDisplay = true
    }

    private func lineFrame(_ fraction: Double) -> NSRect {
        NSRect(x: (CGFloat(fraction) * bounds.width).rounded(), y: 0, width: 1, height: bounds.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 4, bounds.height > 4 else { return }
        let dark = isDark
        ctx.addPath(CGPath(roundedRect: bounds, cornerWidth: 6, cornerHeight: 6, transform: nil))
        ctx.clip()
        ctx.setFillColor(NSColor(white: 0, alpha: dark ? 0.22 : 0.045).cgColor)
        ctx.fill(bounds)

        guard let result else {
            let s = NSAttributedString(string: "Analyzing spectrum…", attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.tertiaryLabelColor])
            s.draw(at: NSPoint(x: bounds.midX - s.size().width / 2, y: bounds.midY - s.size().height / 2))
            return
        }
        let pixels = convertToBacking(bounds).size
        if colored?.size != pixels { colored = colorize(result.intensity, size: pixels, dark: dark) }
        guard let colored else { return }

        let w = bounds.width, end = revealed * w
        let p = CGFloat(progress) * w, h = hoverFraction.map { CGFloat($0) * w }
        func paint(_ image: CGImage, _ x0: CGFloat, _ x1: CGFloat, alpha: CGFloat = 1) {
            let a = max(0, x0), b = min(x1, end)
            guard b > a else { return }
            ctx.saveGState()
            ctx.clip(to: CGRect(x: a, y: 0, width: b - a, height: bounds.height))
            ctx.setAlpha(alpha)
            ctx.draw(image, in: bounds)
            ctx.restoreGState()
        }
        // Same scheme as the waveform: played orange, hover behind the playhead dimmed, hover ahead light orange.
        if let h, h < p {
            paint(colored.played, 0, h)
            paint(colored.played, h, p, alpha: 0.5)
        } else {
            paint(colored.played, 0, p)
        }
        if let h, h > p {
            paint(colored.played, p, h, alpha: 0.55)
            paint(colored.rest, h, w)
        } else {
            paint(colored.rest, p, w)
        }
        drawAxis(result.scale, dark: dark)
        if let cutoff = result.cutoff { drawCutoff(cutoff, result.scale, dark: dark) }
    }

    /// Hairlines with small labels at round frequencies, skipping any that would crowd the one below.
    private func drawAxis(_ scale: FrequencyScale, dark: Bool) {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(white: dark ? 0 : 1, alpha: 0.9)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = .zero
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium),
            .foregroundColor: NSColor(white: dark ? 1 : 0, alpha: 0.5),
            .shadow: shadow,
        ]
        NSColor(white: dark ? 1 : 0, alpha: 0.07).setFill()
        var lastY = -CGFloat.infinity
        for f in [100.0, 200, 500, 1000, 2000, 5000, 10000, 15000, 20000, 30000, 40000] where f < scale.nyquist {
            let y = (CGFloat(scale.position(f)) * bounds.height).rounded()
            guard y - lastY >= 16, y < bounds.height - 12 else { continue }
            lastY = y
            NSRect(x: 0, y: y, width: bounds.width, height: 1).fill()
            let label = f >= 1000 ? "\(Int(f / 1000))k" : "\(Int(f))"
            NSAttributedString(string: label, attributes: attrs).draw(at: NSPoint(x: 6, y: y + 1))
        }
    }

    private func drawCutoff(_ hz: Double, _ scale: FrequencyScale, dark: Bool) {
        let y = (CGFloat(scale.position(hz)) * bounds.height).rounded() + 0.5
        let khz = String(format: "%.1f kHz", hz / 1000)
        var note = "Cutoff \(khz)"
        if isLossless && scale.nyquist <= 24_000 && hz < 20_500 {
            note += " · typical of a lossy source"
        } else if isLossless && scale.nyquist > 24_000 && hz < 24_500 {
            note += " · likely upsampled"
        }
        let warn = note.count > khz.count + 7
        let color = warn ? Palette.orangeTop : NSColor(white: dark ? 1 : 0, alpha: 0.6)

        let line = NSBezierPath()
        line.move(to: NSPoint(x: 0, y: y))
        line.line(to: NSPoint(x: bounds.width, y: y))
        line.lineWidth = 1
        line.setLineDash([3, 3], count: 2, phase: 0)
        color.withAlphaComponent(warn ? 0.85 : 0.35).setStroke()
        line.stroke()
        badge(note, x: bounds.width - 4, align: .right, bottom: y + 18 < bounds.height ? y + 3 : y - 18, text: color,
              background: NSColor(white: dark ? 0 : 1, alpha: 0.7), size: 10)
    }

    // MARK: Colouring

    private typealias Stop = (at: CGFloat, color: NSColor)

    private func colorize(_ intensity: CGImage, size: CGSize, dark: Bool) -> (rest: CGImage, played: CGImage, size: CGSize)? {
        let w = Int(size.width), h = Int(size.height)
        guard w > 0, h > 0,
              let gray = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        gray.interpolationQuality = .high
        gray.draw(intensity, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = gray.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let stride = gray.bytesPerRow

        func image(_ stops: [Stop]) -> CGImage? {
            let lut = Self.lut(stops)
            var px = [UInt32](repeating: 0, count: w * h)
            for y in 0..<h {
                let row = data + y * stride
                for x in 0..<w { px[y * w + x] = lut[Int(row[x])] }
            }
            guard let provider = CGDataProvider(data: px.withUnsafeBufferPointer { Data(buffer: $0) } as CFData) else { return nil }
            return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                           space: CGColorSpace(name: CGColorSpace.sRGB)!,
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                           provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
        func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) -> NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }
        let rest: [Stop] = dark
            ? [(0, c(0.55, 0.6, 0.75, 0)), (0.35, c(0.55, 0.6, 0.75, 0.3)), (0.7, c(0.8, 0.83, 0.9, 0.72)), (1, c(1, 1, 1, 1))]
            : [(0, c(0.3, 0.33, 0.42, 0)), (0.35, c(0.3, 0.33, 0.42, 0.25)), (0.7, c(0.16, 0.18, 0.25, 0.6)), (1, c(0.04, 0.04, 0.08, 0.92))]
        let played: [Stop] = dark
            ? [(0, Palette.orangeDark.withAlphaComponent(0)), (0.3, Palette.orangeDark.withAlphaComponent(0.55)),
               (0.6, Palette.orange.withAlphaComponent(0.95)), (0.85, Palette.orangeTop), (1, c(1, 0.86, 0.66, 1))]
            : [(0, Palette.orangeTop.withAlphaComponent(0)), (0.3, Palette.orangeTop.withAlphaComponent(0.4)),
               (0.6, Palette.orange.withAlphaComponent(0.85)), (0.85, Palette.orangeDark), (1, c(0.42, 0.12, 0, 1))]
        guard let r = image(rest), let p = image(played) else { return nil }
        return (r, p, size)
    }

    /// 256 premultiplied RGBA pixels along the colour stops; gamma > 1 keeps the noise floor faint.
    private static func lut(_ stops: [Stop], gamma: CGFloat = 1.4) -> [UInt32] {
        let comps = stops.map { s -> (at: CGFloat, rgba: [CGFloat]) in
            let c = s.color.usingColorSpace(.sRGB)!
            return (s.at, [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent])
        }
        return (0..<256).map { i in
            let v = pow(CGFloat(i) / 255, gamma)
            let j = min(comps.lastIndex { $0.at <= v } ?? 0, comps.count - 2)
            let (a, b) = (comps[j], comps[j + 1])
            let t = min(max((v - a.at) / (b.at - a.at), 0), 1)
            let rgba = (0..<4).map { a.rgba[$0] + (b.rgba[$0] - a.rgba[$0]) * t }
            func byte(_ x: CGFloat) -> UInt32 { UInt32((min(max(x, 0), 1) * 255).rounded()) }
            return byte(rgba[0] * rgba[3]) | byte(rgba[1] * rgba[3]) << 8 | byte(rgba[2] * rgba[3]) << 16 | byte(rgba[3]) << 24
        }
    }
}
