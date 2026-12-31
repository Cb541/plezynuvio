@preconcurrency import AVFoundation
import Foundation
import SpatialAudioBridge
import SpatialAudioPlayback

/// Kept abstract so the normal player continues to deploy on tvOS 17–25.
/// The concrete renderer is constructed only under an OS 26 availability check.
@MainActor
protocol NuvioSpatialSession: AnyObject {
    var ready: Bool { get }
    var running: Bool { get }
    var queuedSeconds: Double { get }
    var compressedSeconds: Double { get }
    var activatorRunning: Bool { get }
    var sourceInfo: NuvioSpatialSourceInfo? { get }
    var outputInfo: NuvioSpatialOutputInfo? { get }
    var rendererState: NuvioSpatialRendererState { get }
    var sourceBitrateEstimate: Double? { get }
    var clockDeltaMs: Double? { get }
    var waitingForVideoClock: Bool { get }
    var refilling: Bool { get }
    var refillCount: Int { get }
    var lastSeekInfo: String? { get }
    func prepare(at second: Double, fastSeek: Bool)
    func synchronize(to second: Double, playing: Bool) -> Bool
    func suspend()
    /// Cancel obsolete audio packets while retaining the selected track/container.
    func cancelPreparation()
    func stop()
}

/// Experimental audiovisual bridge: the existing MPV engine remains the video
/// clock and decoder. The sidecar reads just the selected TrueHD track's audio
/// packets from a second HTTP-range reader and renders 7.1.4 APAC via tvOS.
/// This is channel-rendered spatial audio, not original TrueHD bitstream output.
///
/// User-visible errors intentionally avoid including the signed media URL.
@available(tvOS 26.0, *)
@MainActor
final class NuvioSpatialAudioSession: NuvioSpatialSession {
    private let url: URL
    private let sourceID: UInt64?
    private let title: String?
    private let language: String?
    private let onReady: () -> Void
    private let onFailure: (String) -> Void
    private let onBuffering: () -> Void
    private var file: MatroskaFile?
    private var byteSource: NuvioSpatialBufferedByteSource?
    private var track: MatroskaAudioTrack?
    private var synchronizer: AVSampleBufferRenderSynchronizer?
    private var activator: AtmosOutputActivator?
    private var renderer: SpatialAudioRenderer?
    private var packetQueue: NuvioSpatialPacketQueue?
    private var producer: Task<Void, Never>?
    private var sourceGeneration: Int?
    private(set) var lastSeekInfo: String?
    private var feed: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var operation = 0
    private var configuredSession = false
    private var previousMode: AVAudioSession.Mode?
    private var lastCorrection = ProcessInfo.processInfo.systemUptime
    private var lastAudioHealth = ProcessInfo.processInfo.systemUptime
    private var bufferPolicy = NuvioSpatialBufferPolicy(now: ProcessInfo.processInfo.systemUptime)
    private var feedEnded = false
    private var clockProgress = NuvioSpatialClockProgress()
    private(set) var waitingForVideoClock = false
    var refilling: Bool { bufferPolicy.recovering }
    var refillCount: Int { bufferPolicy.refillCount }
    private(set) var ready = false
    private(set) var running = false
    private(set) var queuedSeconds = 0.0
    private(set) var compressedSeconds = 0.0
    var activatorRunning: Bool { activator?.isActive ?? false }
    var sourceInfo: NuvioSpatialSourceInfo? {
        guard let track else { return nil }
        return NuvioSpatialSourceInfo(codec: track.codecID, trackNumber: track.number,
            channels: track.channels, sampleRate: track.sampleRate,
            title: track.name, language: track.language)
    }
    private(set) var outputInfo: NuvioSpatialOutputInfo?
    private(set) var rendererState: NuvioSpatialRendererState = .idle
    private(set) var sourceBitrateEstimate: Double?
    private(set) var clockDeltaMs: Double?

    init(url: URL, sourceID: UInt64?, title: String?, language: String?,
         onReady: @escaping () -> Void, onBuffering: @escaping () -> Void,
         onFailure: @escaping (String) -> Void) {
        self.url = url
        self.sourceID = sourceID
        self.title = title
        self.language = language
        self.onReady = onReady
        self.onBuffering = onBuffering
        self.onFailure = onFailure
    }

    func prepare(at second: Double, fastSeek: Bool) {
        // Keep the HDMI activator attached across seeks. begin(at:) is the
        // library's supported way to flush the old APAC timeline.
        resetTimeline(keepingPipeline: fastSeek)
        let generation = operation
        let start = CMTime(seconds: max(0, second), preferredTimescale: 48000)
        let startedAt = ProcessInfo.processInfo.systemUptime
        feed = Task { [weak self] in
            guard let self else { return }
            do {
                let source: MatroskaFile
                let selected: MatroskaAudioTrack
                let input: NuvioSpatialBufferedByteSource
                if let file = self.file, let track = self.track, let existing = self.byteSource {
                    input = existing
                    source = file
                    selected = track
                } else {
                    input = NuvioSpatialBufferedByteSource(url: self.url)
                    do { source = try await MatroskaFile.open(input) }
                    catch {
                        guard self.operation == generation, !Task.isCancelled else { return }
                        if let issue = error as? NuvioSpatialRangeIssue {
                            self.fail(issue.message)
                        } else {
                            self.fail("The TrueHD stream's Matroska metadata could not be read. Choose a valid seekable MKV or reopen the stream.")
                        }
                        return
                    }
                    let tracks = source.audioTracks.filter { $0.codecID == "A_TRUEHD" }
                    let candidates = tracks.map {
                        NuvioSpatialTrackCandidate(number: $0.number, name: $0.name,
                                                  language: $0.language, sampleRate: $0.sampleRate)
                    }
                    guard let number = NuvioSpatialAudioPolicy.select(sourceID: self.sourceID,
                        name: self.title, language: self.language, candidates: candidates),
                          let match = tracks.first(where: { $0.number == number }) else {
                        guard self.operation == generation, !Task.isCancelled else { return }
                        self.fail("Could not match the selected 48 kHz TrueHD track unambiguously.")
                        return
                    }
                    selected = match
                    guard self.operation == generation, !Task.isCancelled else { return }
                    self.file = source
                    self.byteSource = input
                    self.track = selected
                }
                guard self.operation == generation, !Task.isCancelled else { return }
                let queue: NuvioSpatialPacketQueue
                let epoch: Int
                let cached: Bool
                if fastSeek, let existing = self.packetQueue,
                   let cachedEpoch = await existing.seek(to: start.seconds) {
                    guard self.operation == generation, !Task.isCancelled else { return }
                    queue = existing
                    epoch = cachedEpoch
                    cached = true
                } else {
                    guard self.operation == generation, !Task.isCancelled else { return }
                    self.stopProducer()
                    let fresh = NuvioSpatialPacketQueue()
                    try await input.begin(generation: generation, fastSeek: fastSeek)
                    guard self.operation == generation, !Task.isCancelled else {
                        await input.cancel(generation: generation)
                        return
                    }
                    queue = fresh
                    epoch = await fresh.newConsumer()
                    guard self.operation == generation, !Task.isCancelled else {
                        await input.cancel(generation: generation)
                        return
                    }
                    self.packetQueue = fresh
                    self.sourceGeneration = generation
                    cached = false
                    // Keep the parser running across cached seeks. Only a
                    // cache miss restarts its validated HTTP byte source.
                    self.producer = Task.detached(priority: .userInitiated) {
                        do {
                            var batcher = NuvioSpatialBatcher()
                            for try await packet in source.packets(of: selected, from: start) {
                                try Task.checkCancellation()
                                if let batch = batcher.append(packet.data, at: packet.time.seconds,
                                                             syncPoint: packet.isSyncPoint) {
                                    try await fresh.append(batch)
                                }
                            }
                            if let batch = batcher.finish() { try await fresh.append(batch) }
                            await fresh.finish()
                        } catch {
                            await fresh.finish(error: error)
                        }
                    }
                }
                self.bufferPolicy = NuvioSpatialBufferPolicy(now: startedAt, fastSeek: fastSeek,
                                                             cachedSeek: cached)
                if fastSeek {
                    self.lastSeekInfo = cached ? "Cached TrueHD packets" : "Remote TrueHD packets"
                    NSLog("[NuvioSpatial] seek at %.2fs: %@", second, self.lastSeekInfo ?? "")
                }
                if !self.configuredSession {
                    self.previousMode = AVAudioSession.sharedInstance().mode
                    self.configuredSession = true
                    try AtmosOutputActivator.configureAudioSession()
                }
                let sync: AVSampleBufferRenderSynchronizer
                let audio: SpatialAudioRenderer
                if let existingSync = self.synchronizer, let existingAudio = self.renderer,
                   self.activator != nil {
                    sync = existingSync
                    audio = existingAudio
                } else {
                    sync = AVSampleBufferRenderSynchronizer()
                    let configuration = APACConfiguration(layout: .sevenOneFour)
                    audio = try SpatialAudioRenderer(codec: .trueHDAtmos,
                        configuration: configuration, synchronizer: sync)
                    self.outputInfo = NuvioSpatialOutputInfo(layout: "7.1.4",
                        channels: configuration.layout.channelCount, sampleRate: 48000,
                        targetBitrate: configuration.bitRate)
                    let atmosphere = AtmosOutputActivator()
                    atmosphere.attach(to: sync)
                    self.synchronizer = sync
                    self.renderer = audio
                    self.activator = atmosphere
                }
                sync.setRate(0, time: start)
                self.rendererState = .waiting
                try await audio.begin(at: start)
                guard self.operation == generation, !Task.isCancelled else { return }
                self.startMonitoring(audio: audio, queue: queue, generation: generation,
                                     startedAt: startedAt)
                while let batch = try await queue.next(consumer: epoch) {
                    try Task.checkCancellation()
                    try await audio.enqueue(batch.bytes,
                        time: CMTime(seconds: batch.firstTime, preferredTimescale: 1_000_000_000))
                }
                try await audio.endOfStream()
                guard self.operation == generation, !Task.isCancelled else { return }
                self.feedEnded = true
            } catch {
                guard self.operation == generation, !Task.isCancelled else { return }
                NSLog("[NuvioSpatial] TrueHD render failed (%@)", String(describing: type(of: error)))
                if let issue = error as? NuvioSpatialRangeIssue {
                    self.fail(issue.message)
                } else if let spatial = error as? SpatialAudioError {
                    switch spatial {
                    case .source:
                        self.fail("TrueHD packet metadata could not be read. Reopen the stream.")
                    case .unsupported:
                        self.fail("The selected TrueHD track does not contain a supported Atmos presentation.")
                    default:
                        self.fail("TrueHD object rendering failed.")
                    }
                } else {
                    self.fail("TrueHD object rendering failed.")
                }
            }
        }
    }

    // Observe only after begin(at:) has flushed the old timeline. Otherwise
    // the retained renderer might report the previous seek's samples as ready.
    private func startMonitoring(audio: SpatialAudioRenderer, queue: NuvioSpatialPacketQueue,
                                 generation: Int, startedAt: Double) {
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.operation == generation else { return }
                do {
                    let queued = await audio.queuedAhead
                    let available = queued.seconds
                    let sampledClock = self.synchronizer?.currentTime().seconds
                    let renderedEnd: Double? = sampledClock.flatMap { clock in
                        clock.isFinite && available.isFinite && available > 0.05 ? clock + available : nil
                    }
                    let readyToStart = await audio.isReadyToPlay
                    let status = await audio.renderingStatus
                    let reservoir = await queue.snapshot()
                    let uptime = ProcessInfo.processInfo.systemUptime
                    guard self.operation == generation, !Task.isCancelled else { return }
                    self.queuedSeconds = available.isFinite ? max(0, available) : 0
                    self.compressedSeconds = reservoir.seconds
                    self.rendererState = status == .rendering ? .rendering : (status == .failed ? .failed : .waiting)
                    if reservoir.seconds >= 1, reservoir.bytes > 0 {
                        let estimate = Double(reservoir.bytes) * 8 / reservoir.seconds
                        if estimate.isFinite {
                            self.sourceBitrateEstimate = self.sourceBitrateEstimate.map { 0.8 * $0 + 0.2 * estimate } ?? estimate
                        }
                    }
                    if status == .failed || self.activator?.error != nil {
                        self.fail("Apple spatial audio renderer rejected the stream.")
                        return
                    }
                    let action = self.bufferPolicy.observe(queued: self.queuedSeconds,
                        rendererReady: readyToStart, running: self.running,
                        final: self.feedEnded, now: uptime, compressedAhead: reservoir.seconds,
                        producerEnded: reservoir.ended, reservoirFull: reservoir.saturated,
                        renderedEnd: renderedEnd)
                    switch action {
                    case .none: break
                    case .ready:
                        self.ready = true
                        NSLog("[NuvioSpatial] ready: %.2fs rendered, %.2fs compressed", self.queuedSeconds, self.compressedSeconds)
                        if let seekInfo = self.lastSeekInfo, !self.bufferPolicy.recovering,
                           !seekInfo.contains(" · ") {
                            self.lastSeekInfo = seekInfo + String(format: " · %.2f s audio prep", uptime - startedAt)
                        }
                        self.lastAudioHealth = uptime
                        self.onReady()
                    case .refill:
                        NSLog("[NuvioSpatial] refill: %.2fs rendered, %.2fs compressed", self.queuedSeconds, self.compressedSeconds)
                        self.holdForRefill()
                    case .exhausted:
                        self.fail(reservoir.seconds > 2 ?
                            "TrueHD conversion could not keep up with playback." :
                            "TrueHD audio delivery could not keep up with playback.")
                        return
                    case .timeout:
                        self.fail("Spatial audio buffer could not refill in time.")
                        return
                    }
                    if self.running && self.ready && uptime - self.lastAudioHealth > 8 && !self.activatorRunning {
                        self.fail("The native Atmos output activator did not start.")
                        return
                    }
                }
                try? await Task.sleep(nanoseconds: self.ready ? 100_000_000 : 50_000_000)
            }
        }
    }

    /// Returns false only for a genuine unexpected timeline discontinuity.
    /// A buffer/clock repair leaves the renderer, demux and queue intact.
    func synchronize(to second: Double, playing: Bool) -> Bool {
        guard ready, let synchronizer else { return true }
        let now = ProcessInfo.processInfo.systemUptime
        let current = synchronizer.currentTime().seconds
        clockDeltaMs = current.isFinite && second.isFinite ? (current - second) * 1000 : nil
        if !playing { waitingForVideoClock = false }
        let progress = clockProgress.observe(video: second, now: now, playing: playing)
        let action = NuvioSpatialAudioPolicy.sync(video: second, audio: current,
            running: playing, wasRunning: running, sinceCorrection: now - lastCorrection,
            queuedAhead: queuedSeconds, stalled: progress.stalled,
            discontinuity: progress.discontinuity, final: feedEnded)
        switch action {
        case .none:
            if playing && !running && (progress.stalled || current - second > 0.14) {
                waitingForVideoClock = true
            }
        case .rebuffer:
            suspend()
            return false
        case .pause:
            suspend()
        case .hold:
            // Freeze at the current audio timestamp, not a stale video
            // timestamp: jumping backwards can exhaust already played audio.
            synchronizer.rate = 0
            running = false
            waitingForVideoClock = true
            bufferPolicy.suspendLowWater()
        case .start, .align:
            let time = CMTime(seconds: max(0, second, current), preferredTimescale: 48000)
            synchronizer.setRate(1, time: time)
            if !running { lastAudioHealth = now; bufferPolicy.suspendLowWater() }
            running = true
            waitingForVideoClock = false
            lastCorrection = now
        case .refill:
            // Advance the paused native clock to the video's target. This
            // frees capacity for the existing encoder to fill at that time;
            // never destroy a decoder just for a short clock mismatch.
            switch bufferPolicy.requestRefill(now: now) {
            case .refill:
                synchronizer.setRate(0, time: CMTime(seconds: max(0, second), preferredTimescale: 48000))
                NSLog("[NuvioSpatial] clock refill: delta %.2fs, queued %.2fs", second - current, queuedSeconds)
                holdForRefill()
            case .exhausted:
                fail("TrueHD spatial clock could not stabilize after repeated buffer recovery.")
            default: break
            }
        }
        return true
    }

    private func holdForRefill() {
        ready = false
        suspend()
        onBuffering()
    }

    func suspend() {
        if running { synchronizer?.rate = 0 }
        running = false
        waitingForVideoClock = false
        clockProgress.reset()
        bufferPolicy.suspendLowWater()
    }

    func cancelPreparation() {
        // The user may be browsing thumbnails or pressing skip repeatedly.
        // Keep the producer/cache and the Atmos route warm until commit.
        resetTimeline(keepingPipeline: true)
    }

    func stop() {
        resetTimeline()
        file = nil
        sourceBitrateEstimate = nil
        byteSource = nil
        track = nil
        if configuredSession, let previousMode {
            // Do not deactivate the session: MPV's PCM output is still alive.
            try? AVAudioSession.sharedInstance().setMode(previousMode)
        }
        configuredSession = false
    }

    private func stopProducer() {
        producer?.cancel()
        producer = nil
        packetQueue = nil
        if let input = byteSource, let generation = sourceGeneration {
            Task { await input.cancel(generation: generation) }
        }
        sourceGeneration = nil
    }

    private func resetTimeline(keepingPipeline: Bool = false) {
        operation += 1
        synchronizer?.rate = 0
        feed?.cancel()
        monitor?.cancel()
        feed = nil
        monitor = nil
        if !keepingPipeline {
            stopProducer()
            activator?.detach()
            activator = nil
            renderer = nil
            synchronizer = nil
            outputInfo = nil
            lastSeekInfo = nil
        }
        ready = false
        running = false
        queuedSeconds = 0
        compressedSeconds = 0
        rendererState = keepingPipeline && renderer != nil ? .waiting : .idle
        clockDeltaMs = nil
        clockProgress.reset()
        waitingForVideoClock = false
        feedEnded = false
        bufferPolicy.suspendLowWater()
    }

    private func fail(_ reason: String) {
        // The controller decides whether this error belongs to an obsolete
        // seek. Keep verified container metadata until it explicitly stops
        // the session; a recovery should not re-open a signed URL needlessly.
        resetTimeline()
        onFailure(reason)
    }
}
