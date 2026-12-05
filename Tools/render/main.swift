import AppKit

// Dev tool: renders the preview for an audio file to a PNG without going through Quick Look.
// usage: render <audio> <out.png> [progress 0-1] [hover 0-1]   (env LIGHT=1 for light mode)
let args = CommandLine.arguments
guard args.count >= 3 else { print("usage: render <audio> <out.png> [progress] [hover]"); exit(1) }
let url = URL(fileURLWithPath: args[1])
let out = URL(fileURLWithPath: args[2])
let progress = args.count > 3 ? Double(args[3]) ?? 0 : 0
let hover = args.count > 4 ? Double(args[4]) : nil
let env = ProcessInfo.processInfo.environment
let dark = env["LIGHT"] == nil

final class Backdrop: NSView {
    var color = NSColor.black
    override func draw(_ dirtyRect: NSRect) { color.setFill(); bounds.fill() }
}

_ = NSApplication.shared
NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
let vc = PreviewViewController()
let size = vc.view.frame.size == .zero ? NSSize(width: 760, height: 250) : vc.preferredContentSize
let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
let backdrop = Backdrop(frame: NSRect(origin: .zero, size: size))
backdrop.color = dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.94, alpha: 1)
window.contentView = backdrop
vc.view.frame = backdrop.bounds
vc.view.autoresizingMask = [.width, .height]
backdrop.addSubview(vc.view)

var ready = false
vc.onReady = { ready = true }
vc.autoplay = false
let t0 = Date()
vc.preparePreviewOfFile(at: url) { _ in }
vc.viewDidAppear()   // analysis starts once the preview is on screen
while !ready && Date().timeIntervalSince(t0) < 60 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
print(String(format: "ready in %.3fs", Date().timeIntervalSince(t0)))
RunLoop.main.run(until: Date().addingTimeInterval(0.6))   // let the grow-in animation finish
vc.spectrogram.progress = progress
vc.spectrogram.hoverFraction = hover

vc.waveform.progress = progress
vc.waveform.currentTime = progress * vc.waveform.duration
vc.waveform.hoverFraction = hover
vc.playButton.isPlaying = progress > 0
backdrop.layoutSubtreeIfNeeded()
backdrop.display()

let rep = backdrop.bitmapImageRepForCachingDisplay(in: backdrop.bounds)!
backdrop.cacheDisplay(in: backdrop.bounds, to: rep)
try! rep.representation(using: .png, properties: [:])!.write(to: out)
print("wrote \(out.path)")
