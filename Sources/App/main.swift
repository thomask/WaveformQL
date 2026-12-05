import Cocoa

// Host app for the Quick Look extension. Also does the format conversions the sandboxed extension can't:
//   waveformql://convert?path=<file>&to=flac|aiff|wav[&rate=44100|48000]&job=<id>   (sent by the preview's Convert buttons)
//   WaveformQL --convert <file> <flac|aiff|wav> [44100|48000]                       (command line, for testing)
// rate: resample (for 88.2/96 kHz sources) instead of a bit-exact copy.
// Runs without a Dock icon (LSUIElement) and quits when idle.

let conversionFinished = Notification.Name("io.github.thomask.waveformql.conversion")

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--convert"), args.count > i + 2 {
    guard let target = LosslessFormat(rawValue: args[i + 2]) else {
        fputs("unknown format \(args[i + 2])\n", stderr)
        exit(2)
    }
    do {
        let rate = args.count > i + 3 ? Double(args[i + 3]) : nil
        print(try Converter.convert(URL(fileURLWithPath: args[i + 1]), to: target, sampleRate: rate).path)
        exit(0)
    } catch {
        fputs("error: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var running = 0
    private var receivedRequest = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Launched by double-click rather than by a convert request: switch the preview on and say what this app is.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard !self.receivedRequest else { return }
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

    func application(_ application: NSApplication, open urls: [URL]) {
        urls.forEach(handle)
    }

    private func handle(_ url: URL) {
        receivedRequest = true
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func param(_ name: String) -> String? { query.first { $0.name == name }?.value }
        guard url.scheme == "waveformql", url.host == "convert", let path = param("path"),
              let target = param("to").flatMap(LosslessFormat.init), let job = param("job") else { return }

        running += 1
        DispatchQueue.global(qos: .userInitiated).async {
            let result: String
            do {
                let out = try Converter.convert(URL(fileURLWithPath: path), to: target, sampleRate: param("rate").flatMap(Double.init))
                result = "ok\t\(out.lastPathComponent)"
            } catch {
                result = "error\t\(error.localizedDescription)"
            }
            DispatchQueue.main.async {
                DistributedNotificationCenter.default().postNotificationName(
                    conversionFinished, object: "\(job)\t\(result)", userInfo: nil, deliverImmediately: true)
                self.running -= 1
                self.quitWhenIdle()
            }
        }
    }

    private func quitWhenIdle() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            if self.running == 0 { NSApp.terminate(nil) }
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
