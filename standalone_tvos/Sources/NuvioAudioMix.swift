import Foundation

enum NuvioAudioPreset: Int, Codable, CaseIterable {
    case original, cinema, dialogue, music, night, custom
    var title: String {
        switch self {
        case .original: return "Original"
        case .cinema: return "Cinema"
        case .dialogue: return "Dialogue"
        case .music: return "Music"
        case .night: return "Night"
        case .custom: return "Custom"
        }
    }
    func mix(custom: NuvioAudioMix) -> NuvioAudioMix {
        switch self {
        case .original: return NuvioAudioMix()
        case .cinema: return NuvioAudioMix(center: 1, surround: 2, bands: [0, 1, 1, 0, 0, 0, 0, 0, 1, 0])
        case .dialogue: return NuvioAudioMix(center: 3, presence: true, bands: [-2, -1, 0, 0, 0, 0, 1, 1, 0, 0])
        case .music: return NuvioAudioMix(bands: [1, 1, 0, 0, 0, 0, 0, 0, 1, 1])
        case .night: return NuvioAudioMix(center: 2, presence: true, compression: true, leveling: true, bands: [-2, -2, -1, 0, 0, 0, 0, 0, 0, 0])
        case .custom: return custom
        }
    }
}

struct NuvioAudioMix: Codable, Equatable {
    static let frequencies = [31, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    var center = 0
    var surround = 0
    var presence = false
    var compression = false
    var leveling = false
    var bands = Array(repeating: 0, count: 10)

    func sanitized() -> NuvioAudioMix {
        var copy = self
        copy.center = Self.clamp(center)
        copy.surround = Self.clamp(surround)
        copy.bands = Self.frequencies.indices.map { index in
            bands.indices.contains(index) ? Self.clamp(bands[index]) : 0
        }
        return copy
    }
    static func clamp(_ value: Int) -> Int { max(-6, min(6, value)) }

    static func loadCustom() -> NuvioAudioMix {
        guard let data = UserDefaults.standard.data(forKey: "Nuvio.AudioCustomMix"),
              let mix = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return mix.sanitized()
    }
    func saveCustom() {
        if let data = try? JSONEncoder().encode(sanitized()) {
            UserDefaults.standard.set(data, forKey: "Nuvio.AudioCustomMix")
        }
    }

    /// Use only exact, recognized source layouts. Unknown/height layouts are
    /// not remapped. Preserve LFE and every unadjusted channel.
    static func channelMap(_ raw: String) -> (layout: String, channels: [String])? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let supported: [(String, [String])] = [
            ("mono", ["FC"]), ("stereo", ["FL", "FR"]),
            ("2.1", ["FL", "FR", "LFE"]), ("3.0", ["FL", "FR", "FC"]),
            ("quad", ["FL", "FR", "BL", "BR"]),
            ("4.0", ["FL", "FR", "FC", "BC"]),
            ("5.0", ["FL", "FR", "FC", "BL", "BR"]),
            ("5.0(side)", ["FL", "FR", "FC", "SL", "SR"]),
            ("5.1", ["FL", "FR", "FC", "LFE", "BL", "BR"]),
            ("5.1(side)", ["FL", "FR", "FC", "LFE", "SL", "SR"]),
            ("6.1", ["FL", "FR", "FC", "LFE", "BC", "SL", "SR"]),
            ("7.1", ["FL", "FR", "FC", "LFE", "BL", "BR", "SL", "SR"])
        ]
        for (layout, channels) in supported {
            if key == layout || key == channels.joined(separator: "-").lowercased() {
                return (layout, channels)
            }
        }
        return nil
    }

    private static func gain(_ db: Int) -> String {
        String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), pow(10, Double(db) / 20))
    }

    /// MPV/FFmpeg processing works on decoded PCM, never native Atmos.
    /// Conservative shared headroom protects peaks
    /// when positive gains are requested. A completely neutral mix is empty.
    func filter(layout rawLayout: String, sampleRate: Int = 48000, includeLeveling: Bool = true) -> String {
        let mix = sanitized()
        var graph: [String] = []
        var headroom = 0
        if let map = Self.channelMap(rawLayout), map.channels.count > 2 {
            let surrounds = Set(["BL", "BR", "SL", "SR", "BC"])
            let gains = map.channels.map { ch in ch == "FC" ? mix.center :
                (surrounds.contains(ch) ? mix.surround : 0) }
            if gains.contains(where: { $0 != 0 }) {
                headroom = max(headroom, gains.max() ?? 0)
                let terms = zip(map.channels, gains).map { ch, db in
                    "\(ch)=\(Self.gain(db))*\(ch)"
                }
                graph.append("pan=\(map.layout)|" + terms.joined(separator: "|"))
            }
        }
        for (frequency, db) in zip(Self.frequencies, mix.bands) where db != 0 && frequency < sampleRate / 2 {
            graph.append("equalizer=f=\(frequency):t=o:w=1:g=\(db)")
        }
        // Conservative shared headroom, never an independent channel limiter.
        headroom += mix.bands.reduce(0) { $0 + max(0, $1) }
        if mix.presence {
            graph.append("equalizer=f=2200:t=o:w=2:g=2")
            headroom += 2
        }
        if headroom > 0 { graph.insert("volume=-\(headroom)dB", at: 0) }
        // The exact Apple FFmpeg allowlist includes loudnorm and aresample,
        // but excludes acompressor, dynaudnorm and alimiter. Use linked EBU
        // loudness normalization here; tighter range is the Night setting.
        if includeLeveling && (mix.leveling || mix.compression) {
            let lra = mix.compression ? 5 : 11
            graph.append("loudnorm=I=-18:LRA=\(lra):TP=-2:linear=false")
            let rate = (32000...192000).contains(sampleRate) ? sampleRate : 48000
            graph.append("aresample=\(rate)")
        }
        return graph.isEmpty ? "" : "@nuvio-audio:lavfi=[\(graph.joined(separator: ","))]"
    }
}

enum NuvioImmersiveAudio {
    /// Codec alone does not prove Atmos object metadata.
    static func hint(codec: String, title: String, profile: String = "") -> Bool {
        let value = (codec + " " + title + " " + profile).lowercased()
        return ["atmos", "joc", "truehd", "true hd", "eac3", "e-ac-3",
                "ec-3", "dolby digital plus", "dts:x", "dtsx", "dts-hd", "dts"].contains(where: value.contains)
    }
    static func nativeDolbyCodec(_ codec: String) -> Bool {
        let normalized = codec.lowercased().replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
        return normalized.contains("eac3") || normalized.contains("ec3") ||
            normalized.contains("dolbydigitalplus")
    }
    static func nativeOutputVerified(driver: String, format: String) -> Bool {
        let f = format.lowercased()
        return driver.lowercased() == "avfoundation" && f.contains("spdif") &&
            nativeDolbyCodec(f)
    }
    static func explicitlyAtmos(_ title: String) -> Bool {
        let value = title.lowercased()
        return value.contains("atmos") || value.contains("joc")
    }
    static func adaptiveLayout(maxChannels: Int) -> String {
        if maxChannels >= 8 { return "mono,stereo,5.1,7.1" }
        if maxChannels >= 6 { return "mono,stereo,5.1" }
        return "auto-safe"
    }
}

/// Startup selection uses the actual MPV track inventory. Codec is required;
/// titles can rank compatible tracks but can never substitute for a real codec.
enum NuvioAutoDolbyPolicy {
    private static func language(_ track: [String: String]) -> String? {
        let raw = (track["lang"] ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let primary = raw.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        if ["en", "eng", "english"].contains(primary) { return "en" }
        if ["", "und", "unknown", "mul", "zxx"].contains(primary) { return nil }
        return primary
    }

    private static func isAlternateNarration(_ track: [String: String]) -> Bool {
        let title = (track["title"] ?? "").lowercased()
        return ["commentary", "audio description", "descriptive", "director",
                "described video"].contains(where: title.contains)
    }

    private static func isEnglish(_ track: [String: String]) -> Bool {
        if let lang = language(track) { return lang == "en" }
        return (track["title"] ?? "").lowercased().contains("english")
    }

    private static func rank(_ track: [String: String], currentID: String?) -> Int {
        let label = (track["title"] ?? "") + " " + (track["codec-desc"] ?? "")
        let channels = max(1, min(8, Int(track["demux-channel-count"] ?? "") ??
            Int(track["audio-channels"] ?? "") ?? 2))
        let bitrate = max(0, min(20, (Int(track["demux-bitrate"] ?? "") ?? 0) / 100_000))
        return (NuvioImmersiveAudio.explicitlyAtmos(label) ? 10_000 : 0)
            + channels * 100 + bitrate + (track["id"] == currentID ? 1 : 0)
    }

    struct Choices: Equatable {
        let trueHD: String?
        let nativeDDPlus: String?
    }

    /// One ordered plan per playback. The caller decides whether tvOS, the
    /// URL and the container can support the experimental TrueHD renderer.
    static func choices(tracks: [[String: String]], currentID: String?,
                        preferEnglish: Bool, tryTrueHD: Bool, tryNative: Bool) -> Choices {
        let spatial = tryTrueHD ? choose(tracks: tracks, currentID: currentID,
            preferEnglish: preferEnglish, eligible: { track in
                let codec = (track["codec"] ?? "").lowercased()
                    .replacingOccurrences(of: "-", with: "").replacingOccurrences(of: " ", with: "")
                guard codec == "truehd" || codec == "dolbytruehd" else { return false }
                // The pinned TrueHD bridge currently matches 48 kHz tracks.
                if let rate = Int(track["demux-samplerate"] ?? ""), rate > 0 { return rate == 48000 }
                return true
            }) : nil
        let native = tryNative ? target(tracks: tracks, currentID: currentID,
                                        preferEnglish: preferEnglish) : nil
        return Choices(trueHD: spatial, nativeDDPlus: native)
    }

    static func target(tracks: [[String: String]], currentID: String?,
                       preferEnglish: Bool) -> String? {
        choose(tracks: tracks, currentID: currentID, preferEnglish: preferEnglish,
               eligible: { NuvioImmersiveAudio.nativeDolbyCodec($0["codec"] ?? "") })
    }

    private static func choose(tracks: [[String: String]], currentID: String?,
                               preferEnglish: Bool,
                               eligible: ([String: String]) -> Bool) -> String? {
        let audio = tracks.filter { $0["type"] == "audio" && !($0["id"] ?? "").isEmpty }
        let current = currentID.flatMap { id in audio.first { $0["id"] == id } }
        let compatible = audio.filter { eligible($0) && !isAlternateNarration($0) }
        func best(_ candidates: [[String: String]]) -> String? {
            candidates.max { rank($0, currentID: currentID) < rank($1, currentID: currentID) }?["id"]
        }
        if preferEnglish {
            if let english = best(compatible.filter(isEnglish)) { return english }
            // Do not change language solely for a codec when MPV already
            // selected a compatible unlabelled track.
            if let current, language(current) == nil, !isAlternateNarration(current), eligible(current) {
                return current["id"]
            }
            if audio.contains(where: { isEnglish($0) && !isAlternateNarration($0) }) { return nil }
        }
        guard let current else { return nil }
        if eligible(current) { return current["id"] }
        guard let lang = language(current), !isAlternateNarration(current) else { return nil }
        return best(compatible.filter { language($0) == lang })
    }
}
