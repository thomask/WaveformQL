import AppKit

enum Palette {
    static let orange = NSColor(srgbRed: 1.0, green: 0.333, blue: 0.0, alpha: 1)      // #FF5500
    static let orangeTop = NSColor(srgbRed: 1.0, green: 0.49, blue: 0.16, alpha: 1)   // #FF7D29
    static let orangeDark = NSColor(srgbRed: 0.70, green: 0.24, blue: 0.0, alpha: 1)
}

func formatTime(_ t: TimeInterval) -> String {
    let s = max(0, Int(t))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}

/// Quick Look holds every click in the preview until the double-click interval has passed (~0.5 s) or the button is
/// released, then delivers mouseDown late; mouse moves arrive on time. So while the pointer is over a control we
/// watch the button ourselves and act on the press right away; the late events for that press are then ignored.
final class PressWatcher {
    var onDown: (() -> Void)?
    var onUp: (() -> Void)?
    /// Set when a press was handled here; the owner clears it when the late event for that press arrives.
    var handledEarly = false
    private var timer: Timer?
    private var down = false

    func pointerEntered() {
        down = NSEvent.pressedMouseButtons & 1 != 0   // a press that started elsewhere isn't ours
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func pointerExited() {
        timer?.invalidate()
        timer = nil
    }

    private func poll() {
        let now = NSEvent.pressedMouseButtons & 1 != 0
        guard now != down else { return }
        down = now
        handledEarly = true
        if now { onDown?() } else { onUp?() }
    }

    deinit { timer?.invalidate() }
}

/// Base for the waveform and spectrogram: playhead/hover state, hover tracking, click/drag to seek.
class ScrubView: NSView {
    var progress: Double = 0 { didSet { if progress != oldValue { positionsChanged() } } }
    var hoverFraction: Double? { didSet { if hoverFraction != oldValue { positionsChanged() } } }
    var onSeek: ((Double) -> Void)?
    var onHover: ((Double?) -> Void)?

    /// Playhead or hover moved. Subclasses with expensive drawing override this to avoid a full redraw.
    func positionsChanged() { needsDisplay = true }

    private var animation: Timer?

    /// Calls `step` with an ease-out curve from 0 to 1 at 60 Hz for `duration` seconds, redrawing each frame.
    func animate(_ duration: Double, _ step: @escaping (CGFloat) -> Void) {
        animation?.invalidate()
        step(0)
        let start = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let t = min(1, (CACurrentMediaTime() - start) / duration)
            step(CGFloat(1 - pow(1 - t, 3)))
            needsDisplay = true
            if t >= 1 { timer.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .common)
        animation = timer
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }
    private var pointer: Double?
    private lazy var press: PressWatcher = {
        let w = PressWatcher()
        w.onDown = { [weak self] in
            guard let self, let f = pointer else { return }
            onSeek?(f)
        }
        return w
    }()

    override func mouseEntered(with event: NSEvent) {
        pointer = fraction(of: event)
        press.pointerEntered()
    }
    override func mouseMoved(with event: NSEvent) {
        pointer = fraction(of: event)
        onHover?(pointer)
    }
    override func mouseExited(with event: NSEvent) {
        pointer = nil
        press.pointerExited()
        onHover?(nil)
    }
    override func mouseDown(with event: NSEvent) {
        if press.handledEarly {   // the late copy of a press we already acted on
            press.handledEarly = false
            return
        }
        onSeek?(fraction(of: event))
    }
    override func mouseDragged(with event: NSEvent) {
        let f = fraction(of: event)
        onHover?(f)
        onSeek?(f)
    }
    private func fraction(of event: NSEvent) -> Double {
        let x = convert(event.locationInWindow, from: nil).x
        return Double(min(max(x / max(bounds.width, 1), 0), 1))
    }

    /// Small label box (time stamps, axis labels). `bottom` is in the view's own coordinate direction.
    func badge(_ string: String, x: CGFloat, align: NSTextAlignment, bottom: CGFloat, text: NSColor,
               background: NSColor = NSColor(white: 0, alpha: 0.82), size: CGFloat = 11) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium),
            .foregroundColor: text,
        ]
        let s = NSAttributedString(string: string, attributes: attrs)
        let w = ceil(s.size().width) + 8, h = ceil(s.size().height) + 2
        var originX: CGFloat
        switch align {
        case .right: originX = x - w
        case .center: originX = x - w / 2
        default: originX = x
        }
        originX = min(max(originX, 0), bounds.width - w)
        let rect = CGRect(x: originX, y: isFlipped ? bottom - h : bottom, width: w, height: h)
        background.setFill()
        rect.fill()
        s.draw(at: CGPoint(x: rect.minX + 4, y: rect.minY + 1))
    }
}

final class PlayButton: NSView {
    var isPlaying = false { didSet { needsDisplay = true } }
    var onPress: (() -> Void)?
    private var pressed = false { didSet { needsDisplay = true } }
    private lazy var press: PressWatcher = {
        let w = PressWatcher()
        w.onDown = { [weak self] in self?.pressed = true }
        w.onUp = { [weak self] in
            self?.pressed = false
            self?.onPress?()
        }
        return w
    }()

    override var intrinsicContentSize: NSSize { NSSize(width: 52, height: 52) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { press.pointerEntered() }
    override func mouseExited(with event: NSEvent) {
        press.pointerExited()
        pressed = false
    }
    override func mouseDown(with event: NSEvent) {
        if !press.handledEarly { pressed = true }
    }
    override func mouseUp(with event: NSEvent) {
        if press.handledEarly {   // late copies of a click we already acted on
            press.handledEarly = false
            return
        }
        pressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
        if pressed {
            Palette.orangeDark.setFill()
            circle.fill()
        } else {
            NSGradient(starting: Palette.orangeTop, ending: Palette.orange)?.draw(in: circle, angle: -90)
        }
        NSColor.white.setFill()
        let c = NSPoint(x: bounds.midX, y: bounds.midY)
        let s = bounds.width * 0.34
        if isPlaying {
            let w = s * 0.3, h = s
            NSBezierPath(roundedRect: NSRect(x: c.x - w * 1.3, y: c.y - h / 2, width: w, height: h), xRadius: 1.5, yRadius: 1.5).fill()
            NSBezierPath(roundedRect: NSRect(x: c.x + w * 0.3, y: c.y - h / 2, width: w, height: h), xRadius: 1.5, yRadius: 1.5).fill()
        } else {
            let p = NSBezierPath()
            p.move(to: NSPoint(x: c.x - s * 0.36, y: c.y - s * 0.52))
            p.line(to: NSPoint(x: c.x - s * 0.36, y: c.y + s * 0.52))
            p.line(to: NSPoint(x: c.x + s * 0.56, y: c.y))
            p.close()
            p.lineJoinStyle = .round
            p.lineWidth = 2
            NSColor.white.setStroke()
            p.fill()
            p.stroke()
        }
    }
}

/// A 1-pt vertical marker; moving it doesn't redraw what's underneath.
final class LineView: NSView {
    var color = NSColor.white
    override func draw(_ dirtyRect: NSRect) { color.setFill(); bounds.fill() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class ArtworkView: NSView {
    var image: NSImage? { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).addClip()
        guard let image, image.size.width > 0, image.size.height > 0 else { drawPlaceholder(); return }
        // aspect fill
        let scale = max(bounds.width / image.size.width, bounds.height / image.size.height)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let rect = NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
    }

    private func drawPlaceholder() {
        NSGradient(colors: [NSColor(srgbRed: 1.0, green: 0.55, blue: 0.25, alpha: 1),
                            NSColor(srgbRed: 0.55, green: 0.22, blue: 0.62, alpha: 1)])?.draw(in: bounds, angle: -50)
        let config = NSImage.SymbolConfiguration(pointSize: bounds.width * 0.32, weight: .regular)
            .applying(.init(paletteColors: [NSColor(white: 1, alpha: 0.85)]))
        guard let note = NSImage(systemSymbolName: "music.note", accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return }
        note.draw(in: NSRect(x: bounds.midX - note.size.width / 2, y: bounds.midY - note.size.height / 2,
                             width: note.size.width, height: note.size.height))
    }
}
