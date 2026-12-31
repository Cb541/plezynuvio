import Foundation

/// Pure selection and synchronization policy for the opt-in spatial audio path.
/// Never silently choose a different language or an ambiguous TrueHD track.
struct NuvioSpatialTrackCandidate: Equatable {
    let number: UInt64
    let name: String?
    let language: String?
    let sampleRate: Double
}

enum NuvioSpatialAudioPolicy {
    static func trueHD(_ codec: String) -> Bool {
        let clean = codec.lowercased().replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
        return clean.contains("truehd")
    }

    private static func normalized(_ string: String?) -> String {
        (string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func language(_ string: String?) -> String {
        let value = normalized(string)
        if ["en", "eng", "english"].contains(value) || value.hasPrefix("en-") { return "en" }
        if value == "und" { return "" }
        return value
    }

    static func select(sourceID: UInt64?, name: String?, language requestedLanguage: String?,
                       candidates: [NuvioSpatialTrackCandidate]) -> UInt64? {
        let title = normalized(name)
        let lang = language(requestedLanguage)
        let compatible = candidates.filter {
            abs($0.sampleRate - 48000) < 1 &&
            (lang.isEmpty || language($0.language).isEmpty || language($0.language) == lang)
        }
        if let sourceID, let exact = compatible.first(where: { $0.number == sourceID }) {
            if title.isEmpty || normalized(exact.name).isEmpty || normalized(exact.name) == title {
                return exact.number
            }
        }
        if !title.isEmpty {
            let names = compatible.filter { normalized($0.name) == title }
            if names.count == 1 { return names[0].number }
            if names.count > 1 { return nil }
        }
        // Only a truly unambiguous track is safe when the container ID is
        // unavailable. Do not use a different titled track as a fallback.
        if compatible.count == 1, title.isEmpty || normalized(compatible[0].name).isEmpty {
            return compatible[0].number
        }
        return nil
    }

    static func presentationTime(video: Double, delayMs: Int) -> Double {
        guard video.isFinite else { return 0 }
        return max(0, video - Double(delayMs) / 1000)
    }

    enum SyncAction: Equatable { case none, pause, hold, start, align, refill, rebuffer }

    /// A stale video clock is not a seek. Pause the audio at its own clock
    /// and let video catch up. If video leads, advance only into known
    /// rendered samples, or refill the SAME renderer at the target.
    static func sync(video: Double, audio: Double, running: Bool, wasRunning: Bool,
                     sinceCorrection: Double, queuedAhead: Double,
                     stalled: Bool = false, discontinuity: Bool = false,
                     final: Bool = false) -> SyncAction {
        guard video.isFinite, audio.isFinite else { return wasRunning ? .pause : .none }
        guard running else { return wasRunning ? .pause : .none }
        if discontinuity { return .rebuffer }
        let delta = video - audio
        // Hysteresis: hold on substantial drift, resume close to the
        // master clock. Never seek audio backwards during network stalls.
        if stalled || delta < (wasRunning ? -0.55 : -0.14) {
            return wasRunning ? .hold : .none
        }
        let available = queuedAhead.isFinite ? max(0, queuedAhead - 0.15) : 0
        if !wasRunning {
            if delta > 0.18 && delta > available && !final { return .refill }
            return .start
        }
        if delta > 0.55 && sinceCorrection >= 1.0 {
            if delta <= available || final { return .align }
            return .refill
        }
        return .none
    }
}

/// Distinguish a real unannounced timeline jump from a stalled clock or a
/// delayed UI timer. Explicit seeks are coalesced by the controller.
struct NuvioSpatialClockProgress {
    private var previous: Double?
    private var sampledAt: Double?
    private var advancedAt: Double?

    mutating func observe(video: Double, now: Double, playing: Bool)
        -> (stalled: Bool, discontinuity: Bool) {
        guard video.isFinite, playing else {
            reset()
            return (false, false)
        }
        let old = previous ?? video
        let elapsed = max(0, now - (sampledAt ?? now))
        let step = video - old
        previous = video
        sampledAt = now
        if advancedAt == nil || step > 0.015 { advancedAt = now }
        let jump = step < -2 || step > max(8, elapsed + 4)
        let stalled = !jump && now - (advancedAt ?? now) >= 0.5
        return (stalled, jump)
    }

    mutating func reset() { self = Self() }
}

/// Limit repeated unexpected discontinuities even when explicit seeks are
/// working normally. A failed sidecar must not loop indefinitely.
struct NuvioSpatialClockRestartBudget {
    private var recent: [Double] = []
    mutating func allow(now: Double) -> Bool {
        recent.removeAll { now - $0 >= 60 }
        guard recent.count < 2 else { return false }
        recent.append(now)
        return true
    }
    mutating func reset() { recent.removeAll() }
}

/// Video and the TrueHD reader compete for the same connection. Give the
/// audio queue room during startup/refill, then expand video read-ahead
/// only after the audio reserve has stabilized. No rapid option oscillation.
struct NuvioSpatialReadAheadPolicy {
    private(set) var target = 12.0
    private var healthySince: Double?
    mutating func observe(now: Double, active: Bool, compressed: Double,
                          videoBuffering: Bool) -> Double {
        if !active || compressed < 4 {
            healthySince = nil
            target = 12
        } else if videoBuffering || compressed >= 9 {
            if healthySince == nil { healthySince = now }
            if now - (healthySince ?? now) >= 3 { target = 24 }
        } else {
            healthySince = nil
        }
        return target
    }
}

/// Coalesce a burst of seek/preview events. An interrupted buffer is invalid
/// immediately, but a new one is only useful after MPV's destination settles.
struct NuvioSpatialSeekRecovery {
    private(set) var pending = false
    private var restartAfter: Double = 0
    static let settleInterval: Double = 0.08

    /// True only for the first interruption in a seek burst. Later events
    /// extend the quiet period without repeatedly tearing down the renderer.
    mutating func interrupt(now: Double) -> Bool {
        let first = !pending
        pending = true
        restartAfter = now + Self.settleInterval
        return first
    }

    func canRestart(now: Double, seeking: Bool) -> Bool {
        pending && !seeking && now >= restartAfter
    }

    mutating func reset() {
        pending = false
        restartAfter = 0
    }
}

/// Native AVFoundation may stop accepting packets while paused. Prefer a
/// meaningful pre-roll, but allow a stable, renderer-ready capacity plateau.
/// A short underrun pauses both clocks and refills the same renderer. Only a
/// persistent stall or repeated underruns warrants the existing fallback.
struct NuvioSpatialBufferPolicy {
    enum Action: Equatable { case none, ready, refill, exhausted, timeout }
    private(set) var priming = true
    private var primingSince: Double
    private var lastGrowth: Double
    private var highWater = 0.0
    private var playbackHighWater = 0.0
    private var lowSince: Double?
    private var lastRenderEnd: Double?
    private var lastRenderProgress: Double?
    private var refillTimes: [Double] = []
    private(set) var recovering = false
    private(set) var refillCount = 0
    private let fastSeek: Bool
    private let cachedSeek: Bool

    init(now: Double, fastSeek: Bool = false, cachedSeek: Bool = false) {
        self.fastSeek = fastSeek
        self.cachedSeek = cachedSeek
        primingSince = now
        lastGrowth = now
    }

    mutating func suspendLowWater() {
        lowSince = nil
        lastRenderEnd = nil
        lastRenderProgress = nil
    }

    mutating func observe(queued: Double, rendererReady: Bool, running: Bool,
                          final: Bool, now: Double, compressedAhead: Double = 12,
                          producerEnded: Bool = false, reservoirFull: Bool = false,
                          renderedEnd: Double? = nil) -> Action {
        let ahead = queued.isFinite ? max(0, queued) : 0
        if priming {
            if ahead > highWater + 0.04 {
                highWater = ahead
                lastGrowth = now
            }
            // Only an explicit seek after a proven playback session uses
            // the lighter pre-roll. Initial startup and starvation refill
            // retain their more conservative targets.
            let quick = fastSeek && !recovering
            let plateau = ahead >= 0.35 && now - lastGrowth >= (quick ? 0.25 : 1.2)
            let renderTarget = quick ? (cachedSeek ? 0.45 : 0.65) : 2.50
            // A native output queue is often capped below our desired render
            // target. The independent compressed reservoir supplies it even
            // while the decoder is blocked on the native queue.
            let reservoirReady = producerEnded || reservoirFull ||
                compressedAhead >= (recovering ? 9.0 : (quick ? (cachedSeek ? 0.65 : 1.25) : 5.0))
            // The end of a very short remaining clip need not fill a normal
            // startup buffer; endOfStream has already flushed the encoder.
            if (reservoirReady && rendererReady && (ahead >= renderTarget || plateau)) ||
                (final && ahead > 0.05) {
                playbackHighWater = ahead
                priming = false
                recovering = false
                lowSince = nil
                return .ready
            }
            if now - primingSince >= (recovering ? 22 : 38) { return .timeout }
            return .none
        }
        // A drained final queue is natural at EOF, not network starvation.
        playbackHighWater = max(playbackHighWater, ahead)
        if let renderedEnd, renderedEnd.isFinite, ahead > 0.05 {
            if let previous = lastRenderEnd {
                if renderedEnd > previous + 0.035 {
                    lastRenderProgress = now
                    lastRenderEnd = renderedEnd
                }
            } else {
                lastRenderEnd = renderedEnd
            }
        }
        // Pause *before* the last sample drains, rather than after a visible
        // dropout. Scale to the actual native renderer's queue capacity.
        let lowWater = min(0.45, max(0.08, playbackHighWater * 0.25))
        guard running, !final, ahead < lowWater else {
            lowSince = nil
            return .none
        }
        // AVFoundation can operate with a shallow rolling queue even
        // after a much larger pre-roll. A continually advancing rendered
        // endpoint is evidence of healthy conversion, not starvation.
        if ahead >= 0.08, let lastRenderProgress, now - lastRenderProgress < 0.25 {
            lowSince = nil
            return .none
        }
        if lowSince == nil { lowSince = now }
        guard now - (lowSince ?? now) >= 0.15 else { return .none }
        return requestRefill(now: now)
    }

    /// Both actual starvation and clock repair reuse this bounded refill path.
    mutating func requestRefill(now: Double) -> Action {
        guard !priming else { return .none }
        refillTimes.removeAll { now - $0 >= 60 }
        guard refillTimes.count < 3 else { return .exhausted }
        refillTimes.append(now)
        refillCount += 1
        priming = true
        recovering = true
        primingSince = now
        lastGrowth = now
        highWater = 0
        suspendLowWater()
        return .refill
    }
}

/// TrueHD is a byte stream of many tiny access units. The renderer only uses
/// the first input timestamp; batching contiguous units avoids a decoder and
/// actor hop for every frame while preserving bytes and their original order.
struct NuvioSpatialPacketSync: Sendable {
    let offset: Int
    let time: Double
    let packetIndex: Int
}

struct NuvioSpatialPacketBatch: Sendable {
    var bytes: Data
    let firstTime: Double
    var lastTime: Double
    var count: Int
    var syncPoints: [NuvioSpatialPacketSync] = []

    /// A new TrueHD decoder must start at a major sync, not an arbitrary
    /// access unit. Preserve exact byte offsets inside normal-sized batches.
    func starting(at sync: NuvioSpatialPacketSync) -> Self {
        let offset = sync.offset
        return Self(bytes: Data(bytes.dropFirst(offset)), firstTime: sync.time,
                    lastTime: lastTime, count: count - sync.packetIndex,
                    syncPoints: syncPoints.filter { $0.offset >= offset }.map {
            NuvioSpatialPacketSync(offset: $0.offset - offset,
                                   time: $0.time, packetIndex: $0.packetIndex - sync.packetIndex)
        })
    }
}

struct NuvioSpatialBatcher {
    private var pending: NuvioSpatialPacketBatch?
    static let byteLimit = 65_536
    static let packetLimit = 144
    static let timeLimit = 0.12

    mutating func append(_ bytes: Data, at time: Double, syncPoint: Bool = false) -> NuvioSpatialPacketBatch? {
        guard !bytes.isEmpty else { return nil }
        if pending != nil,
           pending!.bytes.count + bytes.count <= Self.byteLimit,
           pending!.count < Self.packetLimit,
           time - pending!.firstTime < Self.timeLimit {
            if syncPoint {
                pending!.syncPoints.append(.init(offset: pending!.bytes.count, time: time,
                                                 packetIndex: pending!.count))
            }
            pending!.bytes.append(bytes)
            pending!.lastTime = max(pending!.lastTime, time)
            pending!.count += 1
            return nil
        }
        let previous = pending
        pending = NuvioSpatialPacketBatch(bytes: bytes, firstTime: time, lastTime: time, count: 1,
            syncPoints: syncPoint ? [.init(offset: 0, time: time, packetIndex: 0)] : [])
        return previous
    }

    mutating func finish() -> NuvioSpatialPacketBatch? {
        defer { pending = nil }
        return pending
    }
}

/// Only validated byte ranges enter the Matroska parser. Never put a media
/// URL, CDN hostname, headers or signed token in audio settings or logs.
enum NuvioSpatialRangeIssue: Error, Equatable, Sendable {
    case http(Int), network, invalidRange, shortRead, resourceChanged

    var retryable: Bool {
        switch self {
        case .http(let status): return status == 408 || status == 425 || status == 429 || (500...599).contains(status)
        case .network, .shortRead: return true
        case .invalidRange, .resourceChanged: return false
        }
    }

    var terminal: Bool {
        switch self {
        case .http(401), .http(403), .http(404), .http(410), .resourceChanged: return true
        default: return false
        }
    }

    var message: String {
        switch self {
        case .http(401), .http(403):
            return "TrueHD stream access expired or was denied. Reopen the stream to get a fresh link."
        case .http(404), .http(410):
            return "TrueHD stream link is no longer available. Reopen the stream."
        case .http(200):
            return "The server returned a full file instead of a byte range. Choose a seekable MKV stream."
        case .http(416):
            return "The server rejected the requested TrueHD byte range. Reopen the stream."
        case .http(429):
            return "The media server is rate-limiting TrueHD requests."
        case .http(let status):
            return "The media server rejected a TrueHD request (HTTP \(status))."
        case .network:
            return "The TrueHD audio connection timed out or was interrupted."
        case .invalidRange:
            return "The server returned an invalid byte range for TrueHD audio."
        case .shortRead:
            return "The TrueHD byte range was incomplete after retrying."
        case .resourceChanged:
            return "The stream changed while TrueHD was playing. Reopen the stream."
        }
    }
}

struct NuvioSpatialContentRange: Equatable, Sendable {
    let range: Range<Int64>
    let total: Int64

    static func parse(_ header: String?, requested: Range<Int64>) -> Self? {
        guard let header, !requested.isEmpty, requested.lowerBound >= 0 else { return nil }
        let fields = header.split(whereSeparator: { $0.isWhitespace })
        guard fields.count == 2, fields[0].lowercased() == "bytes" else { return nil }
        let parts = fields[1].split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let total = Int64(parts[1]), total > 0 else { return nil }
        let limits = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard limits.count == 2, let first = Int64(limits[0]), let last = Int64(limits[1]),
              first == requested.lowerBound, first < total, last >= first,
              last <= min(requested.upperBound, total) - 1 else { return nil }
        return Self(range: first..<(last + 1), total: total)
    }
}

/// The container's selected track, independent of MPV's disabled audio decoder.
struct NuvioSpatialSourceInfo: Equatable {
    let codec: String
    let trackNumber: UInt64
    let channels: Int
    let sampleRate: Double
    let title: String?
    let language: String?
}

/// Encoder settings: not a measurement of the receiver's negotiated HDMI format.
struct NuvioSpatialOutputInfo: Equatable {
    let layout: String
    let channels: Int
    let sampleRate: Int
    let targetBitrate: Int
}

enum NuvioSpatialRendererState: Equatable {
    case idle, waiting, rendering, failed
}

enum NuvioAudioInformation {
    static func codec(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "Not reported" }
        let codec = raw.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: " ", with: "")
        if codec.contains("truehd") { return "Dolby TrueHD" }
        if codec.contains("eac3") || codec.contains("dolbydigitalplus") { return "Dolby Digital Plus (E-AC-3)" }
        if codec.contains("ac3") || codec.contains("dolbydigital") { return "Dolby Digital (AC-3)" }
        if codec.contains("dtshd") { return "DTS-HD" }
        if codec.contains("dts") { return "DTS" }
        if codec.contains("aac") { return "AAC" }
        if codec.contains("flac") { return "FLAC" }
        return raw
    }

    static func sampleRate(_ rate: Double?) -> String {
        guard let rate, rate.isFinite, rate > 0 else { return "Rate not reported" }
        let khz = rate / 1000
        return khz.rounded() == khz ? String(format: "%.0f kHz", khz) : String(format: "%.1f kHz", khz)
    }

    static func bitrate(_ rate: Double?) -> String {
        guard let rate, rate.isFinite, rate > 0 else { return "Not reported" }
        return rate >= 1_000_000 ? String(format: "%.2f Mbps", rate / 1_000_000) : String(format: "%.0f kbps", rate / 1000)
    }

    static func spatialStatus(ready: Bool, running: Bool, renderer: NuvioSpatialRendererState,
                              activator: Bool) -> String {
        if renderer == .failed { return "Renderer failed" }
        if !ready { return "Preparing / buffering" }
        if !running { return "Ready · paused" }
        if renderer != .rendering { return "Waiting for audio renderer" }
        return activator ? "Rendering · Atmos activator active" : "Rendering · Atmos activation pending"
    }
}
