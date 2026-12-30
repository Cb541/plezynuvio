import Foundation
func check(_ result: @autoclosure () -> Bool, _ message: String) {
    guard result() else { fatalError(message) }
}
let neutral = NuvioAudioMix()
check(neutral.filter(layout: "7.1").isEmpty, "original is unprocessed")
let dialogue = NuvioAudioPreset.dialogue.mix(custom: neutral)
let graph = dialogue.filter(layout: "5.1(side)")
check(graph.contains("pan=5.1(side)"), "preserve side layout")
check(graph.contains("FC=1.412538*FC"), "center gain +3 dB")
check(graph.contains("LFE=1.000000*LFE"), "LFE is never independently boosted")
check(!dialogue.filter(layout: "stereo").contains("pan="), "no artificial stereo center")
check(!dialogue.filter(layout: "unknown").contains("pan="), "unknown layout is not remapped")
check(NuvioAudioMix.channelMap("fl-fr-fc-lfe-bl-br-sl-sr")?.layout == "7.1", "raw channel map")
let cinema = NuvioAudioPreset.cinema.mix(custom: neutral).filter(layout: "7.1")
check(cinema.contains("BL=1.258925*BL") && cinema.contains("SL=1.258925*SL"), "all base surrounds trimmed")
let custom = NuvioAudioMix(center: 9, surround: -10, bands: [100])
check(custom.sanitized().center == 6 && custom.sanitized().surround == -6, "clamp trims")
check(custom.sanitized().bands.count == 10 && custom.sanitized().bands[0] == 6, "validate saved EQ")
check(NuvioAudioPreset.music.mix(custom: neutral).filter(layout: "stereo").contains("equalizer=f=16000"), "ten band EQ")
let night = NuvioAudioPreset.night.mix(custom: neutral).filter(layout: "7.1", sampleRate: 44100)
check(night.contains("loudnorm=I=-18:LRA=5:TP=-2:linear=false") && night.contains("aresample=44100"), "supported linked leveling, retain rate")
check(!NuvioAudioPreset.cinema.mix(custom: neutral).filter(layout: "stereo").isEmpty, "cinema also changes stereo")
check(!night.contains("dynaudnorm") && !night.contains("acompressor") && !night.contains("alimiter"), "only pinned FFmpeg filters")
check(NuvioAudioMix(leveling: true).filter(layout: "stereo").contains("LRA=11"), "less aggressive volume leveling")
check(NuvioAudioPreset.custom.mix(custom: custom) == custom, "custom preset")
check(NuvioImmersiveAudio.hint(codec: "eac3", title: ""), "possible immersive, not proof")
check(NuvioImmersiveAudio.hint(codec: "truehd", title: ""), "protect TrueHD")
check(!NuvioImmersiveAudio.hint(codec: "aac", title: ""), "AAC PCM path eligible")
check(NuvioImmersiveAudio.explicitlyAtmos("English Dolby Atmos"), "native metadata hint")
check(!NuvioImmersiveAudio.explicitlyAtmos("Dolby Digital Plus"), "not proof of Atmos")
check(NuvioImmersiveAudio.adaptiveLayout(maxChannels: 8).contains("7.1"), "7.1 route")
check(NuvioImmersiveAudio.adaptiveLayout(maxChannels: 6) == "mono,stereo,5.1", "5.1 route")
check(NuvioImmersiveAudio.adaptiveLayout(maxChannels: 0) == "auto-safe", "unknown route safe")
check(NuvioImmersiveAudio.nativeDolbyCodec("eac3") && NuvioImmersiveAudio.nativeDolbyCodec("Dolby Digital Plus"), "DD+ supported")
check(!NuvioImmersiveAudio.nativeDolbyCodec("truehd") && !NuvioImmersiveAudio.nativeDolbyCodec("ac3") && !NuvioImmersiveAudio.nativeDolbyCodec("dts"), "no unsupported object transport")
check(NuvioImmersiveAudio.nativeOutputVerified(driver: "avfoundation", format: "spdif-eac3"), "native output confirmed")
check(!NuvioImmersiveAudio.nativeOutputVerified(driver: "audiounit", format: "spdif-eac3"), "requires correct output driver")
check(!NuvioImmersiveAudio.nativeOutputVerified(driver: "avfoundation", format: "float"), "PCM is not native Dolby")
// Startup uses the actual track-list codec, not the release title, and
// retains language preference and the original PCM option when unsupported.
func audio(_ id: String, _ codec: String, _ language: String = "eng",
           title: String = "", channels: String = "6") -> [String: String] {
    ["type": "audio", "id": id, "codec": codec, "lang": language,
     "title": title, "demux-channel-count": channels]
}
let trueHD = audio("1", "truehd", title: "English Atmos", channels: "8")
let ddPlus = audio("2", "eac3")
let ddAtmos = audio("3", "eac3", title: "English Dolby Atmos")
let commentaryDD = audio("4", "eac3", title: "English Atmos director commentary")
let frenchDD = audio("5", "eac3", "fra", title: "French Atmos")
let frenchPCM = audio("6", "aac", "fra")
let ac3 = audio("7", "ac3", title: "Atmos")
let unknownDD = audio("8", "eac3", "und")
let unknownPCM = audio("9", "aac", "und")
let trackList = [trueHD, ddPlus, ddAtmos, commentaryDD, frenchDD, frenchPCM, ac3, unknownDD, unknownPCM]
check(NuvioAutoDolbyPolicy.target(tracks: trackList, currentID: "1", preferEnglish: true) == "3",
      "native English Atmos before lossless PCM and commentary")
check(NuvioAutoDolbyPolicy.target(tracks: [trueHD, ddPlus], currentID: "1", preferEnglish: true) == "2",
      "English DD+ even without an Atmos label")
check(NuvioAutoDolbyPolicy.target(tracks: [trueHD, ac3, frenchDD], currentID: "1", preferEnglish: true) == nil,
      "keep English PCM when DD+ is only available in another language")
check(NuvioAutoDolbyPolicy.target(tracks: trackList, currentID: "6", preferEnglish: false) == "5",
      "same-language DD+ with best-English disabled")
check(NuvioAutoDolbyPolicy.target(tracks: [frenchPCM, ddPlus], currentID: "6", preferEnglish: false) == nil,
      "don't change languages for transport")
check(NuvioAutoDolbyPolicy.target(tracks: [unknownDD, unknownPCM], currentID: "8", preferEnglish: false) == "8",
      "apply native to an already selected unlabelled DD+ track")
check(NuvioAutoDolbyPolicy.target(tracks: [unknownDD, trueHD], currentID: "8", preferEnglish: true) == "8",
      "already-selected unlabelled DD+ can use native without switching language")
check(NuvioAutoDolbyPolicy.target(tracks: [unknownDD, unknownPCM], currentID: "9", preferEnglish: false) == nil,
      "don't guess the language of another track")
check(NuvioAutoDolbyPolicy.target(tracks: [trueHD, ac3], currentID: "1", preferEnglish: true) == nil,
      "TrueHD and AC3 alone cannot enable native DD+")
check(NuvioAutoDolbyPolicy.target(tracks: [trueHD, commentaryDD], currentID: "1", preferEnglish: true) == nil,
      "no automatic switch to commentary")
check(NuvioAutoDolbyPolicy.target(tracks: [], currentID: nil, preferEnglish: true) == nil,
      "unavailable track list does not request native mode")
// The automatic plan retains separate eligible candidates, so a failure
// in TrueHD can fall through to native E-AC-3 without another track scan.
let plainTrueHD = audio("10", "truehd", channels: "8")
let frenchTrueHD = audio("11", "truehd", "fra", title: "French TrueHD Atmos")
let commentaryTrueHD = audio("12", "truehd", title: "English Atmos director commentary")
let trueHD96 = audio("13", "truehd", title: "English TrueHD Atmos").merging(
    ["demux-samplerate": "96000"]) { _, new in new }
let orderedAtmos = [plainTrueHD, trueHD, ddAtmos, frenchTrueHD, commentaryTrueHD, trueHD96]
let preferredAtmos = NuvioAutoDolbyPolicy.choices(tracks: orderedAtmos, currentID: "3",
    preferEnglish: true, tryTrueHD: true, tryNative: true)
check(preferredAtmos.trueHD == "1" && preferredAtmos.nativeDDPlus == "3",
      "prefer true Atmos-labelled TrueHD then native DD+")
let skippedSpatial = NuvioAutoDolbyPolicy.choices(tracks: orderedAtmos, currentID: "3",
    preferEnglish: true, tryTrueHD: false, tryNative: true)
check(skippedSpatial.trueHD == nil && skippedSpatial.nativeDDPlus == "3",
      "ineligible container or disabled experimental mode skips TrueHD")
let noNative = NuvioAutoDolbyPolicy.choices(tracks: orderedAtmos, currentID: "3",
    preferEnglish: true, tryTrueHD: true, tryNative: false)
check(noNative.trueHD == "1" && noNative.nativeDDPlus == nil, "native fallback preference respected")
let highRateOnly = NuvioAutoDolbyPolicy.choices(tracks: [trueHD96, ddAtmos], currentID: "13",
    preferEnglish: true, tryTrueHD: true, tryNative: true)
check(highRateOnly.trueHD == nil && highRateOnly.nativeDDPlus == "3", "skip incompatible TrueHD sample rate")
let wrongLanguage = NuvioAutoDolbyPolicy.choices(tracks: [frenchTrueHD, ddAtmos], currentID: "3",
    preferEnglish: true, tryTrueHD: true, tryNative: true)
check(wrongLanguage.trueHD == nil && wrongLanguage.nativeDDPlus == "3", "don't choose foreign TrueHD over English DD+")
let noAtmos = NuvioAutoDolbyPolicy.choices(tracks: [ac3, frenchPCM], currentID: "7",
    preferEnglish: true, tryTrueHD: true, tryNative: true)
check(noAtmos.trueHD == nil && noAtmos.nativeDDPlus == nil, "neither eligible: normal PCM")
for channels in [6, 8] {
    let selected = 2
    let data = NuvioSpeakerTest.wav(channels: channels, selected: selected)!
    check(data.count == 68 + 36000 * channels * 2, "WAV size")
    check(String(data: data.prefix(4), encoding: .ascii) == "RIFF", "WAV header")
    check(data[40] == (channels == 6 ? 0x3f : 0x3f), "speaker mask low byte")
    check(data[41] == (channels == 6 ? 0 : 6), "speaker mask high byte")
    // Inspect one interior frame: only the selected channel is nonzero.
    let offset = 68 + 1234 * channels * 2
    for channel in 0..<channels {
        let sample = UInt16(data[offset + channel * 2]) | UInt16(data[offset + channel * 2 + 1]) << 8
        check(channel == selected ? sample != 0 : sample == 0, "single channel signal")
    }
}
check(NuvioSpeakerTest.wav(channels: 10, selected: 0) == nil, "no fake height test")
print("Audio mix, route and speaker test checks passed")
