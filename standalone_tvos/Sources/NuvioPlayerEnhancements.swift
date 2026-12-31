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

/// Opt-in Metal enhancement. All HDR and DV paths remain unmodified.
enum NuvioClarity: Int, CaseIterable {
    case off, clean, detail, upscale
    func title(width: Double, height: Double) -> String {
        switch self {
        case .off: return "Off"
        case .clean: return "Grain reduction"
        case .detail: return "Enhanced detail"
        case .upscale: return width > 1920 || height > 1080 ? "Strong detail" : "GPU upscale + detail"
        }
    }

    static func permits(gamma: String, hdr: Bool, dolbyVision: Bool,
                        width: Int, height: Int) -> Bool {
        let knownSDR = ["bt.1886", "bt1886", "srgb", "gamma2.2", "gamma2.4",
                        "bt.709", "bt709", "bt.601", "bt601"].contains(gamma.lowercased())
        return knownSDR && !hdr && !dolbyVision &&
            width >= 16 && height >= 16 && width <= 4096 && height <= 2160
    }
}

/// A predictable left/right path across the information pages. Select
/// cycles through the same pages; Left from audio still returns to File.
enum NuvioMediaInfoPage: Int, CaseIterable {
    case file, audio, pictureFormat, pictureColor, picturePlayback

    var title: String {
        switch self {
        case .file: return "File information"
        case .audio: return "Audio details"
        case .pictureFormat: return "Picture details · Format"
        case .pictureColor: return "Picture details · Color & HDR"
        case .picturePlayback: return "Picture details · Playback"
        }
    }

    var isPicture: Bool { rawValue >= Self.pictureFormat.rawValue }

    func moved(_ direction: Int, wrap: Bool = false) -> Self {
        let last = Self.allCases.count - 1
        let next = rawValue + direction
        let index = wrap ? (next % (last + 1) + last + 1) % (last + 1) : max(0, min(last, next))
        return Self(rawValue: index) ?? self
    }

    var navigationHint: String {
        switch self {
        case .file: return "Right / Select: audio details"
        case .audio: return "Left: file · Right / Select: picture"
        case .pictureFormat: return "Left: audio · Right / Select: color & HDR"
        case .pictureColor: return "Left: format · Right / Select: playback"
        case .picturePlayback: return "Left: color & HDR · Select: file"
        }
    }
}

enum NuvioPictureInformation {
    static func known(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, !["unknown", "auto", "none", "n/a", "?", "null"].contains(value.lowercased())
              else { return nil }
        return value
    }

    static func positive(_ raw: String?) -> Double? {
        guard let raw, let value = Double(raw), value.isFinite, value > 0 else { return nil }
        return value
    }

    static func dimensions(_ width: String?, _ height: String?) -> String {
        guard let w = positive(width), let h = positive(height), w <= 32768, h <= 32768 else { return "Not reported" }
        return "\(Int(w)) × \(Int(h))"
    }

    static func fps(_ raw: String?) -> String {
        positive(raw).map { String(format: "%.3f fps", $0) } ?? "Not reported"
    }

    // These are known decoded pixel formats, not inferred codec/container
    // profiles. Never deduce precision from average bits per pixel.
    static func pixelLayout(_ raw: String?) -> String {
        guard let raw = known(raw) else { return "Not reported" }
        let key = raw.lowercased()
        let layout: String?
        switch key {
        case "nv12", "nv21", "420v", "420f", "yuv420p", "yuvj420p": layout = "8-bit · 4:2:0"
        case "p010", "p010le", "p010be", "x420", "xf20", "yuv420p10", "yuv420p10le", "yuv420p10be": layout = "10-bit · 4:2:0"
        case "yuv420p12", "yuv420p12le", "yuv420p12be", "p012", "p012le", "p012be": layout = "12-bit · 4:2:0"
        case "yuv422p", "yuvj422p", "2vuy", "yuvs": layout = "8-bit · 4:2:2"
        case "x422", "xf22", "p210", "p210le", "p210be", "yuv422p10", "yuv422p10le", "yuv422p10be": layout = "10-bit · 4:2:2"
        case "yuv422p12", "yuv422p12le", "yuv422p12be": layout = "12-bit · 4:2:2"
        case "yuv444p", "yuvj444p": layout = "8-bit · 4:4:4"
        case "x444", "xf44", "yuv444p10", "yuv444p10le", "yuv444p10be": layout = "10-bit · 4:4:4"
        case "yuv444p12", "yuv444p12le", "yuv444p12be": layout = "12-bit · 4:4:4"
        case "bgra", "rgba", "argb", "abgr", "rgb24", "bgr24": layout = "8-bit · RGB"
        default: layout = nil
        }
        return layout.map { $0 + " (" + raw + ")" } ?? raw
    }

    static func transfer(_ raw: String?) -> String {
        guard let raw = known(raw) else { return "Not reported" }
        let key = raw.lowercased()
        if key.contains("smpte2084") || key.contains("pq") { return "PQ (ST 2084)" }
        if key.contains("hlg") || key.contains("arib") { return "HLG (ARIB B67)" }
        if ["bt.1886", "bt1886"].contains(key) { return "BT.1886" }
        return raw
    }

    static func colorTag(_ raw: String?) -> String {
        guard let raw = known(raw) else { return "Not reported" }
        switch raw.lowercased() {
        case "bt.709", "bt709": return "BT.709"
        case "bt.2020", "bt2020": return "BT.2020"
        case "bt.2020-ncl", "bt2020nc", "bt.2020nc": return "BT.2020 non-constant"
        case "bt.2020-cl", "bt2020c": return "BT.2020 constant"
        case "limited", "tv": return "Limited (video)"
        case "full", "pc": return "Full"
        default: return raw
        }
    }

    static func nits(_ raw: String?, allowZero: Bool = false) -> String {
        guard let text = known(raw), let value = Double(text), value.isFinite,
              value >= 0, value <= 10000, (allowZero || value > 0) else { return "Not reported" }
        return String(format: value > 0 && value < 1 ? "%.4g nits" : "%.0f nits", value)
    }

    static func decoder(_ raw: String?) -> String {
        guard let raw = known(raw) else { return "Not reported" }
        switch raw.lowercased() {
        case "videotoolbox": return "VideoToolbox · hardware direct"
        case "videotoolbox-copy": return "VideoToolbox · hardware copy"
        case "no": return "Software"
        default: return raw
        }
    }

    static func dvLayerStatus(profile: Int, conversionMode: String) -> String {
        if profile == 7 {
            return conversionMode == "auto" || conversionMode == "dv81"
                ? "EL discarded · full FEL not reconstructed"
                : "Base layer only · full FEL not reconstructed"
        }
        return profile > 0 ? "Single-layer route · no FEL reconstruction" : "Not applicable"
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

}
