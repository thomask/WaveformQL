import AppKit

/// SoundCloud-style bars: loudness bars above a baseline with a faint reflection below,
/// orange up to the playhead, hover preview, click/drag to seek.
final class WaveformView: ScrubView {
    var levels: [Float] = [] {
        didSet {
            if oldValue.isEmpty && !levels.isEmpty { animate(0.45) { [weak self] in self?.growth = $0 } }
            needsDisplay = true
        }
    }
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0 { didSet { needsDisplay = true } }

    private let barWidth: CGFloat = 2
    private let barGap: CGFloat = 1
    private let upperShare: CGFloat = 0.7
    private var growth: CGFloat = 1

    override var isFlipped: Bool { true }

    private enum Style: Int, CaseIterable { case rest, hoverAhead, played, hoverBehind }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 4 else { return }
        let step = barWidth + barGap
        let count = Int((bounds.width + barGap) / step)
        let baseline = (bounds.height * upperShare).rounded()
        let lowerMax = bounds.height - baseline - 1

        let upper = Style.allCases.map { _ in CGMutablePath() }
        let lower = Style.allCases.map { _ in CGMutablePath() }
        for i in 0..<count {
            let x = CGFloat(i) * step
            let center = Double((x + barWidth / 2) / bounds.width)
            let style: Style
            if center <= progress {
                style = hoverFraction.map { center > $0 } == true ? .hoverBehind : .played
            } else {
                style = hoverFraction.map { center <= $0 } == true ? .hoverAhead : .rest
            }
            let level = levels.isEmpty ? 0 : level(bar: i, of: count) * growth
            let h = max(1, level * baseline)
            upper[style.rawValue].addRoundedRect(in: CGRect(x: x, y: baseline - h, width: barWidth, height: h),
                                                 cornerWidth: min(1, h / 2), cornerHeight: min(1, h / 2))
            let lh = level * lowerMax
            if lh >= 0.5 {
                lower[style.rawValue].addRoundedRect(in: CGRect(x: x, y: baseline + 1, width: barWidth, height: lh),
                                                     cornerWidth: min(1, lh / 2), cornerHeight: min(1, lh / 2))
            }
        }

        let rest = NSColor.labelColor
        fill(ctx, upper[Style.rest.rawValue], rest.withAlphaComponent(0.42))
        fill(ctx, lower[Style.rest.rawValue], rest.withAlphaComponent(0.16))
        fill(ctx, upper[Style.hoverAhead.rawValue], Palette.orange.withAlphaComponent(0.55))
        fill(ctx, lower[Style.hoverAhead.rawValue], Palette.orange.withAlphaComponent(0.22))
        gradient(ctx, upper[Style.played.rawValue], top: Palette.orangeTop, bottom: Palette.orange, height: baseline)
        fill(ctx, lower[Style.played.rawValue], Palette.orange.withAlphaComponent(0.42))
        fill(ctx, upper[Style.hoverBehind.rawValue], Palette.orangeDark)
        fill(ctx, lower[Style.hoverBehind.rawValue], Palette.orangeDark.withAlphaComponent(0.42))

        drawTimes(baseline: baseline)
    }

    /// Loudest bucket under bar `i`.
    private func level(bar i: Int, of count: Int) -> CGFloat {
        let lo = i * levels.count / count
        let hi = min(levels.count, max(lo + 1, (i + 1) * levels.count / count))
        var m: Float = 0
        for j in lo..<hi { m = max(m, levels[j]) }
        return CGFloat(m)
    }

    private func fill(_ ctx: CGContext, _ path: CGPath, _ color: NSColor) {
        guard !path.isEmpty else { return }
        ctx.addPath(path)
        ctx.setFillColor(color.cgColor)
        ctx.fillPath()
    }

    private func gradient(_ ctx: CGContext, _ path: CGPath, top: NSColor, bottom: NSColor, height: CGFloat) {
        guard !path.isEmpty,
              let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                 colors: [top.cgColor, bottom.cgColor] as CFArray, locations: [0, 1]) else { return }
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: height), options: [])
        ctx.restoreGState()
    }

    private func drawTimes(baseline: CGFloat) {
        guard duration > 0 else { return }
        badge(formatTime(duration), x: bounds.maxX, align: .right, bottom: baseline - 3, text: NSColor(white: 0.8, alpha: 1))
        if progress > 0 {
            badge(formatTime(currentTime), x: 0, align: .left, bottom: baseline - 3, text: Palette.orangeTop)
        }
        if let h = hoverFraction {
            badge(formatTime(h * duration), x: CGFloat(h) * bounds.width, align: .center, bottom: baseline - 3,
                  text: .white, background: Palette.orange)
        }
    }
}
