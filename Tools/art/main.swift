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

/// The project site's typefaces (docs/assets/fonts, SIL Open Font License), so the window matches the site.
func siteFont(_ file: String, _ name: String, _ size: CGFloat) -> NSFont {
    let data = try! Data(contentsOf: repo.appendingPathComponent("docs/assets/fonts/\(file)")) as CFData
    let faces = CTFontManagerCreateFontDescriptorsFromData(data) as! [CTFontDescriptor]
    let face = faces.first { CTFontDescriptorCopyAttribute($0, kCTFontNameAttribute) as? String == name }!
    return CTFontCreateWithFontDescriptor(face, size, nil) as NSFont
}

func srgb(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

/// Draws `text` with its first baseline `top` points below the window's top edge (y up, 400 tall), starting at `x`,
/// or ending at `x` when `hanging` (the step numbers hang in the margin, so every line starts on the tiles' edge).
func text(_ ctx: CGContext, _ string: String, _ font: NSFont, _ color: CGColor, x: CGFloat, top: CGFloat, kern: CGFloat = 0,
          hanging: Bool = false) {
    let line = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: NSColor(cgColor: color)!, .kern: kern])
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    line.draw(at: CGPoint(x: hanging ? x - line.size().width : x, y: 400 - top - font.descender))
    NSGraphicsContext.restoreGraphicsState()
}

/// The site's look: a graphite window, the first step as the heading, the next two steps below with orange numbers.
/// Each icon stands on a mid-grey tile because Finder writes the icon names black in light mode and white in dark
/// mode whatever the background: at the tile's foot (#76767c) both have 4.5:1. 20 points taller than the window
/// shows on macOS 26+, plain at the bottom: older macOS has a 4-point shorter title bar, so its window shows more.
func dmgBackground(scale: CGFloat) -> Data {
    png(width: Int(640 * scale), height: Int(420 * scale), scale: scale) { ctx in
        ctx.setFillColor(srgb(0x1c1c20))
        ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 420))
        ctx.translateBy(x: 0, y: 20)
        ctx.drawRadialGradient(gradient([gray(1, 0.06), gray(1, 0)]), startCenter: CGPoint(x: 120, y: 400), startRadius: 0,
                               endCenter: CGPoint(x: 120, y: 400), endRadius: 420, options: [])

        // Tiles: 200×192 round the icon (y 126–254 from the top) and its name (about 258–274).
        for centre in [CGFloat(170), 470] {
            let tile = CGRect(x: centre - 100, y: 400 - 292, width: 200, height: 192)
            let path = CGPath(roundedRect: tile, cornerWidth: 22, cornerHeight: 22, transform: nil)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 24, color: gray(0, 0.45))
            ctx.addPath(path)
            ctx.setFillColor(srgb(0x76767c))
            ctx.fillPath()
            ctx.restoreGState()
            ctx.saveGState()
            ctx.addPath(path)
            ctx.clip()
            ctx.drawLinearGradient(gradient([srgb(0x88888e), srgb(0x76767c)]), start: CGPoint(x: 0, y: tile.maxY),
                                   end: CGPoint(x: 0, y: tile.minY + 60), options: [.drawsAfterEndLocation])
            ctx.addPath(CGPath(roundedRect: tile.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 21.5, cornerHeight: 21.5, transform: nil))
            ctx.setStrokeColor(gray(1, 0.14))
            ctx.setLineWidth(1)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // The arrow is a waveform, like the site's: quiet bars for the shaft, a loud bar shrinking to a point for the
        // head, on the icons' middle line (y 190 from the top), fading in from the app towards Applications.
        let shaft: [CGFloat] = [10, 14, 11, 15, 12, 14]
        let head: [CGFloat] = [56, 46, 36, 26, 16, 8]
        let heights = shaft + head
        let step: CGFloat = 7, width: CGFloat = 4, left: CGFloat = 320 - step * CGFloat(heights.count) / 2
        for (i, h) in heights.enumerated() {
            let fade = min(1, 0.45 + CGFloat(i) / CGFloat(shaft.count) * 0.55)
            bar(ctx, CGRect(x: left + CGFloat(i) * step + (step - width) / 2, y: 210 - h / 2, width: width, height: h),
                radius: 2, [orangeTop.copy(alpha: fade)!, orange.copy(alpha: fade)!])
        }

        let heading = siteFont("hanken-grotesk.woff2", "HankenGrotesk-Regular", 26)
        text(ctx, "1", heading, orange, x: 60, top: 62, hanging: true)
        text(ctx, "Drag WaveformQL onto Applications", heading, srgb(0xf2f2f4), x: 70, top: 62, kern: -0.6)
        let body = siteFont("hanken-grotesk.woff2", "HankenGrotesk-Regular", 12.5)
        let number = siteFont("hanken-grotesk.woff2", "HankenGrotesk-Regular_SemiBold", 12.5)
        for (i, step) in ["Open WaveformQL from Applications. macOS says it can't check the app: click Done.",
                          "In System Settings, Privacy & Security, click Open Anyway and confirm."].enumerated() {
            let top = 330 + CGFloat(i) * 22
            text(ctx, "\(i + 2)", number, orange, x: 60, top: top, hanging: true)
            text(ctx, step, body, srgb(0xc9c9cf), x: 70, top: top)
        }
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
