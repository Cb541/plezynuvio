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
require(NuvioClarity.upscale.title(width: 3840, height: 2160) == "Strong detail", "4K uses detail, not upscale")
require(NuvioClarity.upscale.title(width: 1920, height: 1080) == "GPU upscale + detail", "HD upscale")
require(NuvioClarity.clean.title(width: 1920, height: 1080) == "Grain reduction", "cleanup mode")
require(NuvioClarity.off.rawValue == 0 && NuvioClarity.clean.rawValue == 1 && NuvioClarity.detail.rawValue == 2 && NuvioClarity.upscale.rawValue == 3, "native shader mode contract")
require(!NuvioClarity.permits(gamma: "hlg", hdr: true, dolbyVision: false, width: 3840, height: 2160), "HLG protected")
// File information navigation retains the existing first two pages.
require(NuvioMediaInfoPage.file.moved(1) == .audio, "right opens audio")
require(NuvioMediaInfoPage.audio.moved(1) == .pictureFormat, "right opens picture")
require(NuvioMediaInfoPage.pictureFormat.moved(1) == .pictureColor, "right opens color")
require(NuvioMediaInfoPage.pictureColor.moved(1) == .picturePlayback, "right opens playback")
require(NuvioMediaInfoPage.picturePlayback.moved(1) == .picturePlayback, "right stops at last page")
require(NuvioMediaInfoPage.picturePlayback.moved(1, wrap: true) == .file, "select cycles")
require(NuvioMediaInfoPage.audio.moved(-1) == .file && NuvioMediaInfoPage.file.moved(-1) == .file, "left returns to file")
require(NuvioPictureInformation.pixelLayout("p010") == "10-bit · 4:2:0 (p010)", "decoded P010 precision")
require(NuvioPictureInformation.pixelLayout("420v") == "8-bit · 4:2:0 (420v)", "submitted NV12 precision")
require(NuvioPictureInformation.pixelLayout("videotoolbox") == "videotoolbox", "unknown precision not invented")
require(NuvioPictureInformation.pixelLayout(nil) == "Not reported", "missing pixel format")
require(NuvioPictureInformation.dimensions("3840", "2160") == "3840 × 2160", "actual dimensions")
require(NuvioPictureInformation.dimensions("NaN", "2160") == "Not reported", "invalid dimensions")
require(NuvioPictureInformation.transfer("smpte2084") == "PQ (ST 2084)", "PQ")
require(NuvioPictureInformation.transfer("arib-std-b67") == "HLG (ARIB B67)", "HLG")
require(NuvioPictureInformation.nits("1000") == "1000 nits", "mastering luminance")
require(NuvioPictureInformation.nits("0") == "Not reported", "unknown maximum light level")
require(NuvioPictureInformation.nits("0", allowZero: true) == "0 nits", "reported mastering minimum")
require(NuvioPictureInformation.decoder("videotoolbox-copy") == "VideoToolbox · hardware copy", "copy decoder distinguished")
require(NuvioPictureInformation.dvLayerStatus(profile: 7, conversionMode: "auto").contains("not reconstructed"), "do not falsely claim FEL")
require(NuvioPictureInformation.dvLayerStatus(profile: 0, conversionMode: "auto") == "Not applicable", "SDR/HDR no DV")
let lossless = ["type": "audio", "id": "1", "lang": "eng", "codec": "truehd", "demux-channel-count": "8"]
let stereo = ["type": "audio", "id": "2", "lang": "en", "codec": "aac", "demux-channel-count": "2"]
let commentary = ["type": "audio", "id": "3", "lang": "eng", "title": "Director commentary", "codec": "truehd", "demux-channel-count": "8"]
require(NuvioAudioQuality.preferredEnglishScore(lossless)! > NuvioAudioQuality.preferredEnglishScore(stereo)!, "prefer original surround")
require(NuvioAudioQuality.preferredEnglishScore(commentary) == nil, "avoid commentary")
print("Player enhancement tests passed")
