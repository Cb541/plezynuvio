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
    var activatorRunning: Bool { get }
    func prepare(at second: Double)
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
    private var file: MatroskaFile?
    private var track: MatroskaAudioTrack?
    private var synchronizer: AVSampleBufferRenderSynchronizer?
    private var activator: AtmosOutputActivator?
    private var renderer: SpatialAudioRenderer?
    private var feed: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var operation = 0
    private var configuredSession = false
    private var previousMode: AVAudioSession.Mode?
    private var lastCorrection = ProcessInfo.processInfo.systemUptime
    private var lastAudioHealth = ProcessInfo.processInfo.systemUptime
    private var emptySince: Double?
    private(set) var ready = false
    private(set) var running = false
    private(set) var queuedSeconds = 0.0
    var activatorRunning: Bool { activator?.isActive ?? false }

    init(url: URL, sourceID: UInt64?, title: String?, language: String?,
         onReady: @escaping () -> Void, onFailure: @escaping (String) -> Void) {
        self.url = url
        self.sourceID = sourceID
        self.title = title
        self.language = language
        self.onReady = onReady
        self.onFailure = onFailure
    }

    func prepare(at second: Double) {
        resetTimeline()
        let generation = operation
        let start = CMTime(seconds: max(0, second), preferredTimescale: 48000)
        let startedAt = ProcessInfo.processInfo.systemUptime
        feed = Task { [weak self] in
            guard let self else { return }
            do {
                let source: MatroskaFile
                let selected: MatroskaAudioTrack
                if let file = self.file, let track = self.track {
                    source = file
                    selected = track
                } else {
                    do { source = try await MatroskaFile.open(HTTPByteSource(url: self.url)) }
                    catch {
                        guard self.operation == generation, !Task.isCancelled else { return }
                        self.fail("Spatial beta needs a seekable MKV stream with HTTP range support.")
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
                    self.track = selected
                }
                guard self.operation == generation, !Task.isCancelled else { return }
                if !self.configuredSession {
                    self.previousMode = AVAudioSession.sharedInstance().mode
                    self.configuredSession = true
                    try AtmosOutputActivator.configureAudioSession()
                }
                let sync = AVSampleBufferRenderSynchronizer()
                sync.setRate(0, time: start)
                let audio = try SpatialAudioRenderer(codec: .trueHDAtmos,
                    configuration: APACConfiguration(layout: .sevenOneFour), synchronizer: sync)
                let atmosphere = AtmosOutputActivator()
                atmosphere.attach(to: sync)
                self.synchronizer = sync
                self.renderer = audio
                self.activator = atmosphere
                try await audio.begin(at: start)
                guard self.operation == generation, !Task.isCancelled else { return }
                for try await packet in source.packets(of: selected, from: start) {
                    try Task.checkCancellation()
                    guard self.operation == generation else { return }
                    try await audio.enqueue(packet.data, time: packet.time)
                }
                try await audio.endOfStream()
            } catch {
                guard self.operation == generation, !Task.isCancelled else { return }
                NSLog("[NuvioSpatial] TrueHD render failed (%@)", String(describing: type(of: error)))
                self.fail("TrueHD object rendering failed or the track has no supported Atmos presentation.")
            }
        }
        // The encoder can block on output capacity while an enqueue is in
        // flight. Monitor readiness independently to avoid a paused-clock deadlock.
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.operation == generation else { return }
                let uptime = ProcessInfo.processInfo.systemUptime
                if let audio = self.renderer {
                    let queued = await audio.queuedAhead
                    let available = queued.seconds
                    let readyToStart = await audio.isReadyToPlay
                    let status = await audio.renderingStatus
                    guard self.operation == generation, !Task.isCancelled else { return }
                    self.queuedSeconds = available.isFinite ? max(0, available) : 0
                    if status == .failed || self.activator?.error != nil {
                        self.fail("Apple spatial audio renderer rejected the stream.")
                        return
                    }
                    if !self.ready && readyToStart && self.queuedSeconds > 0.20 {
                        self.ready = true
                        self.lastAudioHealth = uptime
                        self.onReady()
                    } else if self.running && self.ready {
                        if self.queuedSeconds < 0.08 {
                            if self.emptySince == nil { self.emptySince = uptime }
                            if uptime - (self.emptySince ?? uptime) > 2 {
                                self.fail("Spatial audio could not keep up with playback.")
                                return
                            }
                        } else {
                            self.emptySince = nil
                        }
                        if uptime - self.lastAudioHealth > 8 && !self.activatorRunning {
                            self.fail("The native Atmos output activator did not start.")
                            return
                        }
                    }
                }
                if !self.ready && uptime - startedAt > 25 {
                    self.fail("Spatial audio preparation timed out.")
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    /// Returns false for a discontinuity that requires an actual decoder flush
    /// and rebuffer, rather than silently chasing a stale audio timeline.
    func synchronize(to second: Double, playing: Bool) -> Bool {
        guard ready, let synchronizer else { return true }
        let now = ProcessInfo.processInfo.systemUptime
        let current = synchronizer.currentTime().seconds
        let action = NuvioSpatialAudioPolicy.sync(video: second, audio: current,
            running: playing, wasRunning: running, sinceCorrection: now - lastCorrection)
        let time = CMTime(seconds: max(0, second), preferredTimescale: 48000)
        switch action {
        case .none: break
        case .rebuffer: suspend(); return false
        case .pause:
            synchronizer.setRate(0, time: time)
            running = false
            emptySince = nil
        case .start, .align:
            synchronizer.setRate(1, time: time)
            if !running { lastAudioHealth = now; emptySince = nil }
            running = true
            lastCorrection = now
        }
        return true
    }

    func suspend() {
        if running { synchronizer?.rate = 0 }
        running = false
        emptySince = nil
    }

    func cancelPreparation() {
        resetTimeline()
    }

    func stop() {
        resetTimeline()
        file = nil
        track = nil
        if configuredSession, let previousMode {
            // Do not deactivate the session: MPV's PCM output is still alive.
            try? AVAudioSession.sharedInstance().setMode(previousMode)
        }
        configuredSession = false
    }

    private func resetTimeline() {
        operation += 1
        synchronizer?.rate = 0
        activator?.detach()
        feed?.cancel()
        monitor?.cancel()
        feed = nil
        monitor = nil
        activator = nil
        renderer = nil
        synchronizer = nil
        ready = false
        running = false
        queuedSeconds = 0
        emptySince = nil
    }

    private func fail(_ reason: String) {
        stop()
        onFailure(reason)
    }
}
