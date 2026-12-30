import Foundation

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}

let session = UUID()
let callback = "nuvio://external-playback?session=\(session.uuidString)"
require(NuvioCompanionReceipt.session(from: callback) == session, "valid callback")
for invalid in ["https://external-playback?session=\(session)", "nuvio://external-playback/other?session=\(session)", callback + "&position=12", callback + "&session=\(session)", "nuvio://external-playback?session=abc"] {
    require(NuvioCompanionReceipt.session(from: invalid) == nil, "reject malformed callback")
}
let receipt = NuvioCompanionReceipt.receipt(session: session, position: 500, duration: 1200, finished: false)!
let values = Dictionary(uniqueKeysWithValues: URLComponents(url: receipt, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value!) })
require(Double(values["position"]!) == 500 && Double(values["duration"]!) == 1200, "actual seconds")
let finished = NuvioCompanionReceipt.receipt(session: session, position: 1199, duration: 1200, finished: true)!
require(URLComponents(url: finished, resolvingAgainstBaseURL: false)!.queryItems!.contains { $0.name == "position" && Double($0.value!) == 1200 }, "EOF")
require(NuvioCompanionReceipt.receipt(session: session, position: .nan, duration: 100, finished: false) == nil, "reject non-finite receipt")
require(NuvioCompanionReceipt.receipt(session: session, position: 200, duration: 100, finished: false) == nil, "reject out-of-range receipt")
require(NuvioCompanionReceipt.percent("35.5") == 35.5 && NuvioCompanionReceipt.percent("NaN") == nil, "resume percent")
require(NuvioCompanionReceipt.seconds("inf") == 0, "reject infinite resume")
require(NuvioGeometry.adjusted(1, direction: 1, step: 5, limits: 50...200) == 1.05, "5% click")
require(NuvioGeometry.adjusted(1.05, direction: -1, step: 1, limits: 50...200) == 1.04, "1% swipe")
require(NuvioGeometry.adjusted(1.99, direction: 1, step: 5, limits: 50...200) == 2, "upper bound")
require(NuvioGeometry.adjusted(0.51, direction: -1, step: 5, limits: 50...200) == 0.50, "lower bound")
require(NuvioGeometry.adjusted(1, direction: -1, step: 1, limits: 100...250) == 1, "zoom floor")
require(NuvioClarity.permits(gamma: "bt.1886", hdr: false, dolbyVision: false, width: 1920, height: 1080), "SDR")
require(!NuvioClarity.permits(gamma: "bt.1886", hdr: false, dolbyVision: true, width: 1920, height: 1080), "DV always protected")
require(!NuvioClarity.permits(gamma: "pq", hdr: true, dolbyVision: false, width: 3840, height: 2160), "HDR protected")
require(!NuvioClarity.permits(gamma: "", hdr: false, dolbyVision: false, width: 1920, height: 1080), "unknown transfer protected")
require(NuvioClarity.upscale.filters(width: 1920, height: 1080).contains("scale=2560:1440:flags=lanczos"), "bounded upscale")
require(NuvioClarity.upscale.filters(width: 3840, height: 2160).last == "scale=3840:2160:flags=lanczos", "4K preserves final resolution")
for mode in [NuvioClarity.clean, .detail, .upscale] {
    let filters = mode.filters(width: 1920, height: 1080)
    require(filters.count == 2 && filters.allSatisfy { $0.hasPrefix("scale=") }, "only pinned FFmpeg filters")
}
require(NuvioClarity.clean.filters(width: 1920, height: 1080).last == "scale=1920:1080:flags=bicubic", "cleanup keeps resolution")
require(NuvioClarity.off.filters(width: 1920, height: 1080).isEmpty, "off is untouched")
let lossless = ["type": "audio", "id": "1", "lang": "eng", "codec": "truehd", "demux-channel-count": "8"]
let stereo = ["type": "audio", "id": "2", "lang": "en", "codec": "aac", "demux-channel-count": "2"]
let commentary = ["type": "audio", "id": "3", "lang": "eng", "title": "Director commentary", "codec": "truehd", "demux-channel-count": "8"]
require(NuvioAudioQuality.preferredEnglishScore(lossless)! > NuvioAudioQuality.preferredEnglishScore(stereo)!, "prefer original surround")
require(NuvioAudioQuality.preferredEnglishScore(commentary) == nil, "avoid commentary")
print("Player enhancement tests passed")
