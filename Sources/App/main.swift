import Cocoa

// Host app for the Quick Look extension. Opened by hand, it switches the preview on, says so and quits. Runs without
// a Dock icon (LSUIElement). Conversions are done by the converter service inside the extension (ConverterService).

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Opened from the disk image or Downloads, macOS runs a temporary copy: the preview would vanish with it.
        let path = Bundle.main.bundlePath
        let installed = path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory() + "/Applications/")
        if installed { Self.enablePreview() }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = installed ? "WaveformQL is installed" : "Move WaveformQL to Applications first"
        alert.informativeText = installed ? "Select an audio file in Finder and press Space."
            : "Drag WaveformQL into your Applications folder, then open it from there."
        alert.runModal()
        NSApp.terminate(nil)
    }

    /// What build.sh does after installing: register the extension, prefer it for audio, drop Quick Look's caches.
    private static func enablePreview() {
        let appex = Bundle.main.bundleURL.appendingPathComponent("Contents/PlugIns/WaveformPreview.appex").path
        for (tool, args) in [("pluginkit", ["-a", appex]), ("pluginkit", ["-e", "use", "-i", "io.github.thomask.waveformql.preview"]),
                             ("qlmanage", ["-r"]), ("qlmanage", ["-r", "cache"])] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/" + tool)
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
