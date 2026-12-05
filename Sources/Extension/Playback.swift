import AVFoundation

protocol PlaybackOwner: AnyObject {
    /// Playback stopped or finished without this owner asking (another preview took over, track ended, device change).
    func playbackStateChanged()
}

/// One audio engine for the whole extension process. Only one preview plays at a time, and the engine stays warm
/// between previews: starting a FLAC takes ~15 ms this way vs ~400 ms for AVAudioPlayer, seeking ~10 ms.
/// Main thread only, except the cold-start work in `warmUp`/`prepare`, which runs on `setup` while Quick Look is
/// still bringing up the window; every method that touches the engine first waits for that queue.
final class Playback {
    static let shared = Playback()

    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let setup = DispatchQueue(label: "io.github.thomask.waveformql.engine-setup", qos: .userInteractive)
    private var file: AVAudioFile?
    private var connectedFormat: AVAudioFormat?
    private var startFrame: AVAudioFramePosition = 0
    private var generation = 0          // invalidates completion callbacks of segments we stopped ourselves
    private weak var owner: PlaybackOwner?
    private(set) var isPlaying = false

    private init() {
        engine.attach(node)
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self, isPlaying else { return }
            let frame = currentFrame
            halt()
            startFrame = frame
            owner?.playbackStateChanged()
        }
    }

    func isOwned(by o: PlaybackOwner) -> Bool { owner === o }

    /// Creates the output unit (first time in a process: ~100 ms of audio-device setup).
    func warmUp() {
        guard owner == nil else { return }
        setup.async { [engine] in
            let t0 = CFAbsoluteTimeGetCurrent()
            _ = engine.mainMixerNode
            logger.notice("audio output created in \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000), privacy: .public) ms")
        }
    }

    /// Connects and starts the engine for `format` before playback is requested, when nothing else is playing.
    func prepare(for format: AVAudioFormat) {
        guard owner == nil else { return }
        let reconnect = connectedFormat != format
        connectedFormat = format
        setup.async { [engine, node] in
            let t0 = CFAbsoluteTimeGetCurrent()
            if reconnect {
                engine.stop()
                engine.connect(node, to: engine.mainMixerNode, format: format)
            }
            guard !engine.isRunning else { return }
            do {
                try engine.start()
                logger.notice("engine prepared in \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000), privacy: .public) ms")
            } catch {
                logger.error("engine start failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Swaps in another instance of the playing file whose packet table has been scanned: the first seek far into a
    /// FLAC otherwise rescans from the start (~250 ms). The segment already playing keeps its own instance.
    func useForSeeking(_ scanned: AVAudioFile, for o: PlaybackOwner) {
        guard owner === o, scanned.url == file?.url else { return }
        file = scanned
    }

    var duration: TimeInterval {
        guard let file else { return 0 }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    var currentTime: TimeInterval {
        guard let file else { return 0 }
        return Double(currentFrame) / file.processingFormat.sampleRate
    }

    /// Makes `file` the active track for `newOwner`, stopping whatever played before.
    func take(_ newFile: AVAudioFile, for newOwner: PlaybackOwner) {
        setup.sync {}
        let previous = owner
        halt()
        file = newFile
        owner = newOwner
        startFrame = 0
        if connectedFormat != newFile.processingFormat {
            engine.stop()
            engine.connect(node, to: engine.mainMixerNode, format: newFile.processingFormat)
            connectedFormat = newFile.processingFormat
        }
        if let previous, previous !== newOwner { previous.playbackStateChanged() }
    }

    func play(from time: TimeInterval, for o: PlaybackOwner) {
        guard owner === o, let file, file.length > 0 else { return }
        halt()
        let g = generation
        let t0 = CFAbsoluteTimeGetCurrent()
        startFrame = min(max(0, AVAudioFramePosition(time * file.processingFormat.sampleRate)), file.length - 1)
        defer { logger.notice("play from \(Int(time), privacy: .public)s in \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000), privacy: .public) ms") }
        node.scheduleSegment(file, startingFrame: startFrame, frameCount: AVAudioFrameCount(file.length - startFrame), at: nil,
                             completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async { self?.segmentFinished(generation: g) }
        }
        do {
            if !engine.isRunning {
                let t0 = CFAbsoluteTimeGetCurrent()
                try engine.start()
                logger.notice("engine started in \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000), privacy: .public) ms")
            }
            node.play()
            isPlaying = true
        } catch {
            logger.error("engine start failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func pause(for o: PlaybackOwner) {
        guard owner === o, isPlaying else { return }
        let frame = currentFrame
        halt()
        startFrame = frame
    }

    /// Stops and releases the audio device (preview closed). Also when nothing owns it yet: `prepare` may have started it.
    func stop(for o: PlaybackOwner) {
        guard owner === o || owner == nil else { return }
        setup.sync {}
        logger.notice("playback stopped (preview closed)")
        halt()
        engine.stop()
        file = nil
        owner = nil
    }

    /// The owning preview was deallocated without closing (weak owner is gone): don't keep playing into the void.
    func stopIfOrphaned() {
        guard owner == nil, file != nil || engine.isRunning else { return }
        setup.sync {}
        logger.notice("stopping orphaned playback")
        halt()
        engine.stop()
        file = nil
    }

    private var currentFrame: AVAudioFramePosition {
        guard isPlaying, let last = node.lastRenderTime, let t = node.playerTime(forNodeTime: last) else { return startFrame }
        return min(startFrame + max(0, t.sampleTime), file?.length ?? 0)
    }

    private func halt() {
        generation += 1
        node.stop()
        isPlaying = false
    }

    private func segmentFinished(generation g: Int) {
        guard g == generation else { return }
        isPlaying = false
        startFrame = 0
        owner?.playbackStateChanged()
    }
}
