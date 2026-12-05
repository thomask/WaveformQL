import Cocoa
import QuickLookUI
import AVFoundation
import os

let logger = Logger(subsystem: "io.github.thomask.waveformql", category: "preview")

/// Milliseconds since this extension process was launched (for cold-start timing in the logs).
func sinceLaunch() -> Int {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.size
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    sysctl(&mib, 4, &info, &size, nil, 0)
    let start = info.kp_proc.p_starttime
    return Int((Date().timeIntervalSince1970 - (Double(start.tv_sec) + Double(start.tv_usec) / 1e6)) * 1000)
}

/// Name of the distributed notification the host app posts when a conversion finishes.
/// object = "<job id>\t<ok|error>\t<file name or message>" (sandboxed observers don't receive userInfo).
let conversionFinishedNotification = Notification.Name("io.github.thomask.waveformql.conversion")

@objc(PreviewViewController)
final class PreviewViewController: NSViewController, QLPreviewingController, PlaybackOwner {
    let artworkView = ArtworkView()
    let playButton = PlayButton()
    let waveform = WaveformView()
    let spectrogram = SpectrogramView()
    private let artistLabel = makeLabel(size: 13, weight: .regular, color: .secondaryLabelColor)
    private let titleLabel = makeLabel(size: 19, weight: .semibold, color: .labelColor)
    private let detailLabel = makeLabel(size: 11.5, weight: .regular, color: .tertiaryLabelColor)
    private let convertBox = NSStackView()
    private var convertButtons: [NSButton] = []
    private var cdjRate: Double?
    private var rateLabel: String { cdjRate == 44100 ? "44.1 kHz" : "48 kHz" }
    private let convertStatus = makeLabel(size: 11, weight: .regular, color: .secondaryLabelColor)

    private var fileURL: URL?
    private var audioFile: AVAudioFile?
    private var pendingStart: TimeInterval?   // play/seek requested before the file was open
    private var appeared = false
    private var autoplayed = false
    private var analysisStarted = false
    private var closeKeyWasUp = false
    private var pausedByHiding = false
    private var visibilityObserver: NSObjectProtocol?
    var autoplay = true                 // the render tool turns this off
    private var ticker: Timer?
    private let cancel = CancelToken()
    private var conversionJob: String?
    private var readyParts = 0
    var onReady: (() -> Void)?          // metadata, waveform and spectrogram all loaded (used by the render tool)

    override func loadView() {
        logger.notice("loadView @\(sinceLaunch(), privacy: .public)ms")
        Playback.shared.warmUp()
        let root = RootView(frame: NSRect(x: 0, y: 0, width: 860, height: 520))
        root.onWindowChange = { [weak self] window in
            logger.notice("window \(window == nil ? "removed" : "attached", privacy: .public)")
            if window == nil, self?.appeared == true { self?.close(reason: "window removed") }
            self?.observeVisibility(of: window)
        }

        titleLabel.maximumNumberOfLines = 2   // long remix titles next to the convert buttons
        titleLabel.cell?.wraps = true
        titleLabel.cell?.truncatesLastVisibleLine = true
        let text = NSStackView(views: [artistLabel, titleLabel, detailLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3

        convertBox.setViews([convertStatus], in: .top)
        convertBox.orientation = .vertical
        convertBox.alignment = .trailing
        convertBox.spacing = 5
        convertBox.isHidden = true
        convertStatus.alignment = .right
        convertStatus.isHidden = true

        for v in [artworkView, playButton, text, convertBox, waveform, spectrogram] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        let pad: CGFloat = 20
        NSLayoutConstraint.activate([
            artworkView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: pad),
            artworkView.topAnchor.constraint(equalTo: root.topAnchor, constant: pad),
            artworkView.widthAnchor.constraint(equalToConstant: 110),
            artworkView.heightAnchor.constraint(equalToConstant: 110),

            playButton.leadingAnchor.constraint(equalTo: artworkView.trailingAnchor, constant: 18),
            playButton.centerYAnchor.constraint(equalTo: artworkView.centerYAnchor),
            playButton.widthAnchor.constraint(equalToConstant: 52),
            playButton.heightAnchor.constraint(equalToConstant: 52),

            text.leadingAnchor.constraint(equalTo: playButton.trailingAnchor, constant: 14),
            text.centerYAnchor.constraint(equalTo: artworkView.centerYAnchor),
            text.trailingAnchor.constraint(lessThanOrEqualTo: convertBox.leadingAnchor, constant: -16),

            convertBox.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -pad),
            convertBox.centerYAnchor.constraint(equalTo: artworkView.centerYAnchor),
            convertStatus.widthAnchor.constraint(lessThanOrEqualToConstant: 220),

            waveform.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: pad),
            waveform.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -pad),
            waveform.topAnchor.constraint(equalTo: artworkView.bottomAnchor, constant: 18),
            waveform.heightAnchor.constraint(equalToConstant: 110),

            spectrogram.leadingAnchor.constraint(equalTo: waveform.leadingAnchor),
            spectrogram.trailingAnchor.constraint(equalTo: waveform.trailingAnchor),
            spectrogram.topAnchor.constraint(equalTo: waveform.bottomAnchor, constant: 12),
            spectrogram.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -pad),
        ])

        playButton.onPress = { [weak self] in self?.togglePlayback() }
        for scrub in [waveform, spectrogram] as [ScrubView] {
            scrub.onSeek = { [weak self] in self?.seek(to: $0) }
            scrub.onHover = { [weak self] f in
                self?.waveform.hoverFraction = f
                self?.spectrogram.hoverFraction = f
            }
        }
        view = root
        preferredContentSize = root.frame.size
    }

    func preparePreviewOfFile(at url: URL, completionHandler handler: @escaping (Error?) -> Void) {
        logger.notice("preview @\(sinceLaunch(), privacy: .public)ms: \(url.lastPathComponent, privacy: .public)")
        fileURL = url
        // Quick Look gets the view right away; it takes ~70 ms to show it, which is spent opening the file and
        // bringing up the audio engine. Priority: playback, then tags, then waveform, then spectrogram. Analysis waits
        // until the preview is on screen and playing: on a network volume its reads compete with the playback's.
        handler(nil)
        logger.notice("handler @\(sinceLaunch(), privacy: .public)ms")

        Task { [weak self] in
            let file = await Task.detached(priority: .userInitiated) { try? AVAudioFile(forReading: url) }.value
            self?.audioFileOpened(file)
        }
        Task { [weak self] in
            let info = await Task.detached(priority: .userInitiated) { TrackInfo.read(url: url) }.value
            guard let self else { return }
            apply(info)
            partReady()
            if info.artwork == nil {
                let art = await Task.detached(priority: .utility) { await TrackInfo.artworkFromAsset(url: url) }.value
                if let art { artworkView.image = art }
            }
        }
    }

    /// Waveform first; the spectrogram decodes the file again, so it waits until the waveform is on screen. Then the
    /// seek pre-scan, which reads the file once more.
    private func analyzeIfReady() {
        guard appeared, !analysisStarted, let url = fileURL, let file = audioFile else { return }
        analysisStarted = true
        WaveformAnalyzer.load(url: url, cancel: cancel) { [weak self] levels in
            guard let self else { return }
            waveform.levels = levels
            logger.notice("waveform shown @\(sinceLaunch(), privacy: .public)ms")
            partReady()
            SpectrogramAnalyzer.load(url: url, cancel: cancel) { [weak self] result in
                self?.spectrogram.result = result
                logger.notice("spectrogram shown @\(sinceLaunch(), privacy: .public)ms")
                self?.partReady()
                self?.prescanForSeeking(file, url: url)
            }
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        logger.notice("viewDidAppear @\(sinceLaunch(), privacy: .public)ms")
        appeared = true
        startIfReady()
        analyzeIfReady()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        close(reason: "viewWillDisappear")
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        close(reason: "viewDidDisappear")
    }

    /// Stops playback and background work. Called from whichever "preview went away" signal arrives first.
    private func close(reason: String) {
        logger.notice("close: \(reason, privacy: .public)")
        appeared = false
        autoplayed = false
        cancel.cancel()
        stopTicker()
        Playback.shared.stop(for: self)
    }

    private func apply(_ info: TrackInfo) {
        artistLabel.stringValue = info.artist ?? ""
        artistLabel.isHidden = info.artist == nil
        titleLabel.stringValue = info.title
        detailLabel.stringValue = ([info.album].compactMap { $0 } + info.details).joined(separator: "  ·  ")
        artworkView.image = info.artwork
        if waveform.duration == 0 { waveform.duration = info.duration }
        spectrogram.isLossless = info.losslessFormat != nil

        // Lossless sources only: converting MP3/AAC to a lossless container would just bloat the file.
        // Rows: same quality in another format; for 88.2/96 kHz sources also 44.1/48 kHz in any format. Columns line up.
        if let source = info.losslessFormat, convertButtons.isEmpty {
            func row(_ title: String, cd: Bool) -> [NSView] {
                let label = Self.makeLabel(size: 11, weight: .medium, color: .tertiaryLabelColor)
                label.stringValue = title
                return [label] + ["flac", "aiff", "wav"].compactMap { format in
                    guard cd || format != source else { return info.cdjRate != nil ? NSGridCell.emptyContentView : nil }
                    let b = NSButton(title: format.uppercased(), target: self, action: #selector(convertClicked(_:)))
                    b.identifier = NSUserInterfaceItemIdentifier(format)
                    b.tag = cd ? 1 : 0
                    if cd { b.toolTip = "\(format.uppercased()) at \(rateLabel), same bit depth: plays on every CDJ" }
                    b.bezelStyle = .push
                    b.controlSize = .small
                    b.font = .systemFont(ofSize: 11, weight: .medium)
                    convertButtons.append(b)
                    return b
                }
            }
            cdjRate = info.cdjRate
            let grid = NSGridView(views: [row("Convert to", cd: false)] + (cdjRate != nil ? [row(rateLabel, cd: true)] : []))
            grid.rowSpacing = 6
            grid.columnSpacing = 6
            grid.yPlacement = .center
            grid.column(at: 0).xPlacement = .trailing
            convertBox.insertView(grid, at: 0, in: .top)
            convertBox.isHidden = false
        }
    }

    private func partReady() {
        readyParts += 1
        if readyParts == 3 { onReady?() }
    }

    // MARK: Conversion (done by the host app: the extension's sandbox can't write next to the file)

    @objc private func convertClicked(_ sender: NSButton) {
        guard let url = fileURL, let target = sender.identifier?.rawValue else { return }
        let job = UUID().uuidString
        conversionJob = job
        var c = URLComponents()
        c.scheme = "waveformql"
        c.host = "convert"
        c.queryItems = [URLQueryItem(name: "path", value: url.path), URLQueryItem(name: "to", value: target),
                        URLQueryItem(name: "job", value: job)]
            + (sender.tag == 1 ? [URLQueryItem(name: "rate", value: cdjRate.map { String(Int($0)) })] : [])
        guard let request = c.url else { return }

        DistributedNotificationCenter.default().addObserver(self, selector: #selector(conversionFinished(_:)),
                                                            name: conversionFinishedNotification, object: nil)
        setConverting(true, status: "Converting to \(sender.title)\(sender.tag == 1 ? " " + rateLabel : "")…")
        // Needs the "(allow lsopen)" sandbox exception (Extension.entitlements); extensionContext.open always fails here.
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.open(request, configuration: config) { [weak self] _, error in
            guard let error else { return }
            let e = error as NSError
            DispatchQueue.main.async {
                logger.error("could not reach host app: \(e.domain, privacy: .public) \(e.code, privacy: .public) \(String(describing: e.userInfo), privacy: .public)")
                self?.setConverting(false, status: "Couldn't start WaveformQL app")
            }
        }
    }

    @objc private func conversionFinished(_ note: Notification) {
        let parts = (note.object as? String)?.components(separatedBy: "\t") ?? []
        guard parts.count >= 3, parts[0] == conversionJob else { return }
        DispatchQueue.main.async {
            self.setConverting(false, status: parts[1] == "ok" ? "✓ Saved \(parts[2])" : "Failed: \(parts[2])")
        }
    }

    private func setConverting(_ busy: Bool, status: String) {
        convertButtons.forEach { $0.isEnabled = !busy }
        convertStatus.stringValue = status
        convertStatus.isHidden = false
    }

    // MARK: Playback (shared engine, see Playback.swift)

    private func audioFileOpened(_ file: AVAudioFile?) {
        guard let file else {
            logger.error("could not open audio file")
            return
        }
        audioFile = file
        waveform.duration = Double(file.length) / file.processingFormat.sampleRate
        Playback.shared.prepare(for: file.processingFormat)
        startIfReady()
        analyzeIfReady()
    }

    private func prescanForSeeking(_ file: AVAudioFile, url: URL) {
        guard file.fileFormat.streamDescription.pointee.mFormatID != kAudioFormatLinearPCM else { return }
        Task { [weak self] in
            let scanned = await Task.detached(priority: .userInitiated) { () -> AVAudioFile? in
                // Reading the last frame scans the packet table once (setting framePosition alone is lazy).
                guard let f = try? AVAudioFile(forReading: url), f.length > 0,
                      let one = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 1) else { return nil }
                f.framePosition = f.length - 1
                try? f.read(into: one, frameCount: 1)
                return f
            }.value
            guard let self, let scanned, !cancel.isCancelled else { return }
            audioFile = scanned
            Playback.shared.useForSeeking(scanned, for: self)
        }
    }

    /// Autoplay once the view is on screen and the file is open.
    private func startIfReady() {
        guard appeared, autoplay, !autoplayed, isVisible, let file = audioFile else { return }
        closeKeyWasUp = false
        autoplayed = true
        let playback = Playback.shared
        playback.take(file, for: self)
        playback.play(from: pendingStart ?? 0, for: self)
        logger.notice("autoplay @\(sinceLaunch(), privacy: .public)ms")
        pendingStart = nil
        startTicker()
        syncUI()
    }

    private func togglePlayback() {
        let playback = Playback.shared
        guard let file = audioFile else {
            pendingStart = waveform.progress * waveform.duration
            return
        }
        if !playback.isOwned(by: self) {
            playback.take(file, for: self)
            playback.play(from: waveform.progress * playback.duration, for: self)
        } else if playback.isPlaying {
            playback.pause(for: self)
        } else {
            playback.play(from: playback.currentTime, for: self)
        }
        startTicker()
        syncUI()
    }

    private func seek(to fraction: Double) {
        let playback = Playback.shared
        guard let file = audioFile else {
            pendingStart = fraction * waveform.duration
            waveform.progress = fraction
            spectrogram.progress = fraction
            return
        }
        if !playback.isOwned(by: self) { playback.take(file, for: self) }
        playback.play(from: fraction * playback.duration, for: self)
        startTicker()
        syncUI()
    }

    func playbackStateChanged() { syncUI() }

    private func syncUI() {
        let playback = Playback.shared
        if playback.isOwned(by: self), playback.isPlaying, closeKeyPressed() {
            logger.notice("space/esc pressed: stopping before Quick Look's close animation")
            playback.stop(for: self)
        }
        let owned = playback.isOwned(by: self)
        playButton.isPlaying = owned && playback.isPlaying
        if !playButton.isPlaying { stopTicker() }
        guard owned else { return }
        let d = playback.duration, t = playback.currentTime
        waveform.currentTime = t
        waveform.progress = d > 0 ? t / d : 0
        spectrogram.progress = waveform.progress
    }

    /// Quick Look reports a close only after its ~1 s close animation. Space and Esc close the panel, so a fresh press
    /// of either while we're visible stops the audio at once (a press still held from opening the preview doesn't count).
    private func closeKeyPressed() -> Bool {
        let down = CGEventSource.keyState(.combinedSessionState, key: 49) || CGEventSource.keyState(.combinedSessionState, key: 53)
        defer { if !down { closeKeyWasUp = true } }
        return down && closeKeyWasUp && isVisible
    }

    private var isVisible: Bool { view.window?.occlusionState.contains(.visible) == true }

    /// Quick Look doesn't always tell a preview it was switched away from or back to (no appear/disappear calls), so
    /// the preview that is actually on screen is the one that plays: hidden pauses, shown again resumes.
    private func observeVisibility(of window: NSWindow?) {
        if let visibilityObserver { NotificationCenter.default.removeObserver(visibilityObserver) }
        visibilityObserver = nil
        guard let window else { return }
        visibilityObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                                                    object: window, queue: .main) { [weak self] _ in
            self?.visibilityChanged()
        }
    }

    private func visibilityChanged() {
        let playback = Playback.shared
        logger.notice("visible=\(self.isVisible, privacy: .public): \(self.fileURL?.lastPathComponent ?? "", privacy: .public)")
        if isVisible {
            if autoplay, autoplayed, !playback.isOwned(by: self), let file = audioFile {
                // Jumping back and forth, Quick Look re-shows a preview it kept alive and doesn't tell the one it
                // covers: the preview on screen takes the audio back, from where it was.
                playback.take(file, for: self)
                playback.play(from: waveform.progress * playback.duration, for: self)
                startTicker()
            } else if pausedByHiding, playback.isOwned(by: self) {
                playback.play(from: playback.currentTime, for: self)
                startTicker()
            }
            startIfReady()
            pausedByHiding = false
        } else if playback.isOwned(by: self), playback.isPlaying {
            playback.pause(for: self)
            pausedByHiding = true
        }
        syncUI()
    }

    private func startTicker() {
        guard ticker == nil else { return }
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.syncUI() }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    deinit {
        logger.notice("deinit")
        DistributedNotificationCenter.default().removeObserver(self)
        if let visibilityObserver { NotificationCenter.default.removeObserver(visibilityObserver) }
        cancel.cancel()
        ticker?.invalidate()
        DispatchQueue.main.async { Playback.shared.stopIfOrphaned() }
    }

    private static func makeLabel(size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSTextField {
        let l = NSTextField(labelWithString: "")
        l.font = .systemFont(ofSize: size, weight: weight)
        l.textColor = color
        l.lineBreakMode = .byTruncatingTail
        l.maximumNumberOfLines = 1
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return l
    }
}

/// Reports window attach/detach: one of the signals that the preview was closed.
final class RootView: NSView {
    var onWindowChange: ((NSWindow?) -> Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChange?(window)
    }
}
