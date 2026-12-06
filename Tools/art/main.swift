import AppKit

// Draws the app icon and the disk image's window background. Run from anywhere:
//   swift Tools/art/main.swift
// Writes Resources/AppIcon.icns, Resources/DMG-Background.tiff (1x + 2x) and docs/icon.png (README).

let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
let orangeTop = CGColor(srgbRed: 1.0, green: 0.49, blue: 0.16, alpha: 1)    // Palette.orangeTop
let orange = CGColor(srgbRed: 1.0, green: 0.333, blue: 0.0, alpha: 1)       // Palette.orange

func gradient(_ colors: [CGColor]) -> CGGradient { CGGradient(colorsSpace: rgb, colors: colors as CFArray, locations: nil)! }
func gray(_ white: CGFloat, _ alpha: CGFloat = 1) -> CGColor { CGColor(gray: white, alpha: alpha) }

/// A bitmap of `width`×`height` pixels drawn in `units` (y up), as PNG.
func png(width: Int, height: Int, scale: CGFloat, draw: (CGContext) -> Void) -> Data {
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: rgb,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: scale, y: scale)
    draw(ctx)
    return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
}

/// Fills a rounded bar with a vertical gradient.
func bar(_ ctx: CGContext, _ rect: CGRect, radius: CGFloat, _ colors: [CGColor]) {
    ctx.saveGState()
    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
    ctx.clip()
    ctx.drawLinearGradient(gradient(colors), start: CGPoint(x: 0, y: rect.maxY), end: CGPoint(x: 0, y: rect.minY), options: [])
    ctx.restoreGState()
}

// MARK: - App icon (1024 units)

/// Bar heights (0–1) of a track that builds up, drops and fades out; the first `played` bars are orange.
/// Small sizes get fewer, wider bars so they still read as bars.
let detailed: (heights: [CGFloat], played: Int) = ([0.30, 0.46, 0.38, 0.64, 0.84, 0.60, 1.0, 0.80, 0.56, 0.88, 0.52, 0.38, 0.26], 8)
let simple: (heights: [CGFloat], played: Int) = ([0.42, 0.70, 0.55, 1.0, 0.78, 0.86, 0.45], 4)

func icon(pixels: Int) -> Data {
    png(width: pixels, height: pixels, scale: CGFloat(pixels) / 1024) { ctx in
        // Apple's macOS grid: an 824-unit rounded square centred on 1024, a soft shadow under it.
        let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 185, cornerHeight: 185, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: gray(0, 0.45))
        ctx.addPath(tile)
        ctx.setFillColor(gray(0.1))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(tile)
        ctx.clip()
        ctx.drawLinearGradient(gradient([CGColor(srgbRed: 0.19, green: 0.19, blue: 0.21, alpha: 1),
                                         CGColor(srgbRed: 0.075, green: 0.075, blue: 0.085, alpha: 1)]),
                               start: CGPoint(x: 0, y: 924), end: CGPoint(x: 0, y: 100), options: [])
        // Warm glow behind the played part, like the spectrogram's heat.
        ctx.drawRadialGradient(gradient([CGColor(srgbRed: 1, green: 0.33, blue: 0, alpha: 0.22), CGColor(srgbRed: 1, green: 0.33, blue: 0, alpha: 0)]),
                               startCenter: CGPoint(x: 400, y: 470), startRadius: 0,
                               endCenter: CGPoint(x: 400, y: 470), endRadius: 380, options: [])
        // Faint light rim, brightest at the top, so the tile doesn't melt into a dark Dock.
        ctx.addPath(tile)
        ctx.setLineWidth(8)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        ctx.drawLinearGradient(gradient([gray(1, 0.16), gray(1, 0.03)]),
                               start: CGPoint(x: 0, y: 924), end: CGPoint(x: 0, y: 100), options: [])
        ctx.restoreGState()

        // Waveform: bars up from the baseline, reflection below.
        let wave = pixels <= 32 ? simple : detailed
        let span: CGFloat = 600, baseline: CGFloat = 430, maxHeight: CGFloat = 330
        let step = span / CGFloat(wave.heights.count), width = step * (pixels <= 32 ? 0.62 : 0.66), radius = width * 0.22
        for (i, h) in wave.heights.enumerated() {
            let x = 512 - span / 2 + CGFloat(i) * step + (step - width) / 2
            let played = i < wave.played
            bar(ctx, CGRect(x: x, y: baseline, width: width, height: h * maxHeight), radius: radius,
                played ? [orangeTop, orange] : [gray(0.86), gray(0.62)])
            let tint = played ? CGColor(srgbRed: 1, green: 0.33, blue: 0, alpha: 0.42) : gray(0.7, 0.26)
            let depth = h * maxHeight * 0.42
            bar(ctx, CGRect(x: x, y: baseline - 14 - depth, width: width, height: depth), radius: radius, [tint, tint.copy(alpha: 0)!])
        }
    }
}

// MARK: - Disk image background (640×400 points; build.sh puts the icons at (170, 190) and (470, 190))

/// 20 points taller than the window shows on macOS 26+, plain at the bottom: older macOS has a 4-point shorter title
/// bar, so its window shows a little more.
func dmgBackground(scale: CGFloat) -> Data {
    png(width: Int(640 * scale), height: Int(420 * scale), scale: scale) { ctx in
        ctx.translateBy(x: 0, y: 20)
        // Mid graphite: Finder writes the icon names black in light mode and white in dark mode, and both need to
        // stay readable (around #767676 both have ~4.5:1 contrast).
        ctx.drawLinearGradient(gradient([CGColor(srgbRed: 0.50, green: 0.50, blue: 0.53, alpha: 1),
                                         CGColor(srgbRed: 0.43, green: 0.43, blue: 0.46, alpha: 1)]),
                               start: CGPoint(x: 0, y: 400), end: CGPoint(x: 0, y: -20), options: [.drawsAfterEndLocation])
        ctx.drawRadialGradient(gradient([gray(1, 0.07), gray(1, 0)]), startCenter: CGPoint(x: 320, y: 230), startRadius: 0,
                               endCenter: CGPoint(x: 320, y: 230), endRadius: 340, options: [])

        // The arrow is a waveform: quiet, even bars for the shaft, then a loud bar shrinking to a point for the head.
        // Bars are centred on the icons' middle line (y 190 from the top), fading in from the app towards Applications.
        let shaft: [CGFloat] = [12, 16, 13, 18, 14, 17, 13, 16, 14, 17]
        let head: [CGFloat] = [70, 60, 50, 40, 30, 20, 10]
        let heights = shaft + head
        let step: CGFloat = 8, width: CGFloat = 5, left: CGFloat = 320 - step * CGFloat(heights.count) / 2
        for (i, h) in heights.enumerated() {
            let fade = min(1, 0.5 + CGFloat(i) / CGFloat(shaft.count) * 0.5)
            bar(ctx, CGRect(x: left + CGFloat(i) * step + (step - width) / 2, y: 210 - h / 2, width: width, height: h),
                radius: 2, [orangeTop.copy(alpha: fade)!, orange.copy(alpha: fade)!])
        }

        let caption = NSAttributedString(string: "Then open WaveformQL once from Applications to switch the preview on.", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor(white: 1, alpha: 0.85)])
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        caption.draw(at: CGPoint(x: 320 - caption.size().width / 2, y: 52))
        NSGraphicsContext.restoreGraphicsState()
    }
}

// MARK: - Output

let fm = FileManager.default
let temp = fm.temporaryDirectory.appendingPathComponent("WaveformQL-art-\(UUID().uuidString)")
let iconset = temp.appendingPathComponent("AppIcon.iconset")
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: temp) }

func run(_ tool: String, _ args: [String]) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    try p.run()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        try icon(pixels: points * scale).write(to: iconset.appendingPathComponent("icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
    }
}
try run("/usr/bin/iconutil", ["-c", "icns", iconset.path, "-o", repo.appendingPathComponent("Resources/AppIcon.icns").path])
try icon(pixels: 256).write(to: repo.appendingPathComponent("docs/icon.png"))

let bg1 = temp.appendingPathComponent("bg.png"), bg2 = temp.appendingPathComponent("bg@2x.png")
try dmgBackground(scale: 1).write(to: bg1)
try dmgBackground(scale: 2).write(to: bg2)
try run("/usr/bin/tiffutil", ["-cathidpicheck", bg1.path, bg2.path, "-out", repo.appendingPathComponent("Resources/DMG-Background.tiff").path])
print("Wrote Resources/AppIcon.icns, Resources/DMG-Background.tiff, docs/icon.png")
