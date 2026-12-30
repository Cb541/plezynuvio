import Foundation

/// Only the paired Nuvio receipt endpoint is accepted; never open an arbitrary
/// callback supplied in a stream link. No media URL or credentials are returned.
enum NuvioCompanionReceipt {
    static func session(from raw: String?) -> UUID? {
        guard let raw, let url = URLComponents(string: raw),
              url.scheme?.lowercased() == "nuvio",
              url.host?.lowercased() == "external-playback",
              url.path.isEmpty, url.user == nil, url.password == nil,
              url.port == nil, url.fragment == nil,
              let items = url.queryItems, items.count == 1,
              items[0].name == "session", let value = items[0].value else { return nil }
        return UUID(uuidString: value)
    }

    static func seconds(_ raw: String?) -> Double {
        guard let raw, let value = Double(raw), value.isFinite,
              value >= 0, value <= 604800 else { return 0 }
        return value
    }

    static func percent(_ raw: String?) -> Double? {
        guard let raw, let value = Double(raw), value.isFinite,
              (0...100).contains(value) else { return nil }
        return value
    }

    static func receipt(session: UUID, position: Double, duration: Double,
                        finished: Bool) -> URL? {
        guard position.isFinite, position >= 0, duration.isFinite,
              duration > 0, duration <= 604800, position <= duration + 2 else { return nil }
        var result = URLComponents()
        result.scheme = "nuvio"
        result.host = "external-playback"
        let reported = finished ? duration : min(position, duration)
        result.queryItems = [
            URLQueryItem(name: "session", value: session.uuidString),
            URLQueryItem(name: "position", value: String(reported)),
            URLQueryItem(name: "duration", value: String(duration))
        ]
        return result.url
    }
}

enum NuvioGeometry {
    static func adjusted(_ current: Double, direction: Int, step: Int,
                         limits: ClosedRange<Int>) -> Double {
        let percent = Int((current * 100).rounded()) + direction * step
        return Double(max(limits.lowerBound, min(limits.upperBound, percent))) / 100
    }
}

/// Opt-in, non-neural FFmpeg processing. Spatial scaling is capped well below
/// native 4K; HDR/DV are excluded even when HDR color boost is explicitly on.
enum NuvioClarity: Int, CaseIterable {
    case off, clean, detail, upscale
    var title: String {
        switch self {
        case .off: return "Off"
        case .clean: return "Clean"
        case .detail: return "Clean + detail"
        case .upscale: return "Clean + upscale"
        }
    }

    static func permits(gamma: String, hdr: Bool, dolbyVision: Bool,
                        width: Int, height: Int) -> Bool {
        let knownSDR = ["bt.1886", "bt1886", "srgb", "gamma2.2", "gamma2.4",
                        "bt.709", "bt709", "bt.601", "bt601"].contains(gamma.lowercased())
        return knownSDR && !hdr && !dolbyVision &&
            width > 0 && height > 0 && width <= 4096 && height <= 2160
    }

    func filters(width: Int, height: Int) -> [String] {
        guard self != .off, width > 0, height > 0 else { return [] }
        let large = width > 1920 || height > 1080
        // Keep 4K cleanup conservative (no extra upscale/temporal passes).
        var graph = [large ? "hqdn3d=1.2:0.9:0:0" : "hqdn3d=2.0:1.5:2.5:1.8"]
        if self == .detail || self == .upscale {
            graph.append(large ? "unsharp=3:3:0.18:3:3:0" : "unsharp=5:5:0.35:3:3:0")
        }
        if self == .upscale && !large {
            // Maintain aspect ratio and even dimensions; upper bound 2560×1440.
            let factor = min(1.5, min(2560.0 / Double(width), 1440.0 / Double(height)))
            let w = max(2, Int(Double(width) * factor / 2) * 2)
            let h = max(2, Int(Double(height) * factor / 2) * 2)
            if w > width && h > height { graph.append("scale=\(w):\(h):flags=lanczos") }
        }
        return graph
    }
}

enum NuvioAudioOutput: Int, CaseIterable {
    case system, original, stereo, surround51, surround71, adaptive
    var title: String {
        switch self {
        case .system: return "System auto (safe)"
        case .original: return "Original layout"
        case .stereo: return "Stereo"
        case .surround51: return "Up to 5.1"
        case .surround71: return "Up to 7.1"
        case .adaptive: return "Route adaptive"
        }
    }
    var mpvValue: String {
        switch self {
        case .system: return "auto-safe"
        case .original: return "auto"
        case .stereo: return "stereo"
        case .surround51: return "mono,stereo,5.1"
        case .surround71: return "mono,stereo,5.1,7.1"
        case .adaptive: return "auto-safe"
        }
    }
}

enum NuvioAudioQuality {
    static func preferredEnglishScore(_ track: [String: String]) -> Int? {
        guard track["type"] == "audio", let id = track["id"], !id.isEmpty else { return nil }
        let lang = (track["lang"] ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (track["title"] ?? "").lowercased()
        let english = ["en", "eng", "english"].contains(lang) || lang.hasPrefix("en-") ||
            lang.hasPrefix("en_") || title.contains("english")
        guard english else { return nil }
        let commentary = ["commentary", "audio description", "descriptive", "director",
                          "described video"].contains(where: title.contains)
        guard !commentary else { return nil }
        let codec = (track["codec"] ?? "").lowercased()
        let profile = (track["codec-desc"] ?? "").lowercased()
        let declared = Int(track["demux-channel-count"] ?? "") ?? Int(track["audio-channels"] ?? "")
        let layout = ((track["demux-channels"] ?? "") + " " + title).lowercased()
        let channels = max(1, min(8, declared ?? (layout.contains("7.1") ? 8 : (layout.contains("5.1") ? 6 : 2))))
        let lossless = ["truehd", "mlp", "flac", "alac", "pcm", "dts-hd ma",
                        "dts-hd master", "dts-hd ma", "dts hd ma"].contains(where: (codec + " " + title + " " + profile).contains)
        let codecScore = lossless ? 70 : (codec.contains("eac3") || codec.contains("dts") ? 45 :
            (codec.contains("ac3") || codec.contains("aac") ? 30 : 10))
        let bitrate = min(20, max(0, (Int(track["demux-bitrate"] ?? "") ?? 0) / 100_000))
        return channels * 100 + codecScore + bitrate
    }

    /// Modest presence-band EQ (not speech isolation) and an opt-in dynamic
    /// range compressor. Both process decoded PCM, not Atmos object metadata.
    static func filter(dialogue: Bool, quiet: Bool) -> String {
        var filters: [String] = []
        if dialogue { filters.append("equalizer=f=2200:t=o:w=2:g=2") }
        if quiet { filters.append("acompressor=threshold=0.125:ratio=2.5:attack=20:release=250:makeup=1") }
        return filters.isEmpty ? "" : "@nuvio-audio:lavfi=[\(filters.joined(separator: ","))]"
    }
}
