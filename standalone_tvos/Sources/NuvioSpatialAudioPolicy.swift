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

    enum SyncAction: Equatable { case none, pause, start, align, rebuffer }

    static func sync(video: Double, audio: Double, running: Bool, wasRunning: Bool,
                     sinceCorrection: Double) -> SyncAction {
        guard video.isFinite, audio.isFinite else { return .rebuffer }
        let difference = abs(video - audio)
        if difference > 0.9 { return .rebuffer }
        if !running { return wasRunning ? .pause : .none }
        if !wasRunning { return .start }
        // Avoid repeated or jitter-driven clock jumps; video remains master.
        if difference > 0.23 && sinceCorrection >= 2 { return .align }
        return .none
    }
}

/// Coalesce a burst of seek/preview events. An interrupted buffer is invalid
/// immediately, but a new one is only useful after MPV's destination settles.
struct NuvioSpatialSeekRecovery {
    private(set) var pending = false
    private var restartAfter: Double = 0
    static let settleInterval: Double = 0.45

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
