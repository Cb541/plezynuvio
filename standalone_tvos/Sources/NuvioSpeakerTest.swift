import Foundation

/// Generates short, low-level PCM test signals locally. WAVEFORMATEXTENSIBLE
/// includes the actual 5.1 or 7.1 speaker mask. This does not create Atmos
/// height channels and the audio route may remap/downmix the signal.
enum NuvioSpeakerTest {
    static let names51 = ["Front left", "Front right", "Center", "Subwoofer (LFE)", "Surround left", "Surround right"]
    static let names71 = ["Front left", "Front right", "Center", "Subwoofer (LFE)", "Back left", "Back right", "Side left", "Side right"]
    static func wav(channels: Int, selected: Int) -> Data? {
        guard (channels == 6 || channels == 8), (0..<channels).contains(selected) else { return nil }
        let rate = 48000, frames = 36000
        let bytes = frames * channels * 2
        var data = Data()
        func ascii(_ s: String) { data.append(contentsOf: s.utf8) }
        func write<T: FixedWidthInteger>(_ x: T) {
            var little = x.littleEndian
            Swift.withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        ascii("RIFF"); write(UInt32(bytes + 60)); ascii("WAVE")
        ascii("fmt "); write(UInt32(40)); write(UInt16(0xfffe)); write(UInt16(channels))
        write(UInt32(rate)); write(UInt32(rate * channels * 2))
        write(UInt16(channels * 2)); write(UInt16(16)); write(UInt16(22)); write(UInt16(16))
        write(UInt32(channels == 6 ? 0x3f : 0x63f))
        // KSDATAFORMAT_SUBTYPE_PCM
        data.append(contentsOf: [1,0,0,0,0,0,0x10,0,0x80,0,0,0xaa,0,0x38,0x9b,0x71])
        ascii("data"); write(UInt32(bytes))
        let frequency = selected == 3 ? 80.0 : 550.0
        for frame in 0..<frames {
            let fade = min(1, min(Double(frame) / 1200, Double(frames - frame - 1) / 1200))
            let wave = sin(2 * Double.pi * frequency * Double(frame) / Double(rate))
            let sample = Int16(wave * fade * 2400) // below -22 dBFS peak
            for channel in 0..<channels { write(channel == selected ? sample : Int16(0)) }
        }
        return data
    }
}
