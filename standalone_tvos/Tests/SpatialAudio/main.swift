import Foundation

func check(_ result: @autoclosure () -> Bool, _ message: String) {
    guard result() else { fatalError(message) }
}
let english = NuvioSpatialTrackCandidate(number: 2, name: "English TrueHD Atmos", language: "eng", sampleRate: 48000)
let french = NuvioSpatialTrackCandidate(number: 3, name: "French Atmos", language: "fra", sampleRate: 48000)
let commentary = NuvioSpatialTrackCandidate(number: 4, name: "English commentary", language: "en", sampleRate: 48000)
let highRate = NuvioSpatialTrackCandidate(number: 5, name: "TrueHD", language: "en", sampleRate: 96000)
let candidates = [english, french, commentary, highRate]
check(NuvioSpatialAudioPolicy.trueHD("Dolby TrueHD") && !NuvioSpatialAudioPolicy.trueHD("E-AC-3"), "TrueHD only")
check(NuvioSpatialAudioPolicy.select(sourceID: 2, name: english.name, language: "en-US", candidates: candidates) == 2, "exact track ID")
check(NuvioSpatialAudioPolicy.select(sourceID: nil, name: english.name, language: "eng", candidates: candidates) == 2, "unique title")
check(NuvioSpatialAudioPolicy.select(sourceID: 3, name: english.name, language: "en", candidates: candidates) == 2, "reject wrong language ID")
check(NuvioSpatialAudioPolicy.select(sourceID: nil, name: nil, language: "eng", candidates: candidates) == nil, "reject ambiguous audio")
check(NuvioSpatialAudioPolicy.select(sourceID: 5, name: highRate.name, language: "en", candidates: [highRate]) == nil, "reject unsupported rate")
check(NuvioSpatialAudioPolicy.select(sourceID: 2, name: "Another track", language: "eng", candidates: [english]) == nil, "never silently substitute a titled track")
check(NuvioSpatialAudioPolicy.presentationTime(video: 100, delayMs: 250) == 99.75, "positive delay")
check(NuvioSpatialAudioPolicy.presentationTime(video: 0.1, delayMs: 250) == 0, "nonnegative clock")
check(NuvioSpatialAudioPolicy.sync(video: 10, audio: 10.05, running: true, wasRunning: true, sinceCorrection: 10) == .none, "steady")
check(NuvioSpatialAudioPolicy.sync(video: 10, audio: 10.25, running: true, wasRunning: true, sinceCorrection: 1) == .none, "avoid jitter")
check(NuvioSpatialAudioPolicy.sync(video: 10, audio: 10.25, running: true, wasRunning: true, sinceCorrection: 3) == .align, "minor drift correction")
check(NuvioSpatialAudioPolicy.sync(video: 10, audio: 10.05, running: false, wasRunning: true, sinceCorrection: 0) == .pause, "pause")
check(NuvioSpatialAudioPolicy.sync(video: 10, audio: 10.05, running: true, wasRunning: false, sinceCorrection: 0) == .start, "resume")
check(NuvioSpatialAudioPolicy.sync(video: 90, audio: 10, running: true, wasRunning: false, sinceCorrection: 0) == .rebuffer, "seek requires fresh timeline")
// A seek during preparation invalidates one generation, not the user's
// mode preference. Repeated preview/seek events postpone the rebuffer.
var recovery = NuvioSpatialSeekRecovery()
check(!recovery.pending && !recovery.canRestart(now: 10, seeking: false), "nothing to restart when idle")
check(recovery.interrupt(now: 10), "first seek invalidates the preparing buffer")
check(recovery.pending, "spatial mode remains pending")
check(!recovery.canRestart(now: 10.2, seeking: false), "wait for the seek to settle")
check(!recovery.interrupt(now: 10.3), "repeated preview does not tear down again")
check(!recovery.canRestart(now: 10.6, seeking: false), "new seek extends quiet period")
check(!recovery.canRestart(now: 11, seeking: true), "never prepare before MPV seek ends")
check(recovery.canRestart(now: 11, seeking: false), "rebuffer at the final position")
recovery.reset()
check(!recovery.pending && !recovery.canRestart(now: 12, seeking: false), "no duplicate rebuffer")
check(recovery.interrupt(now: 20), "later seek begins a new recovery")
recovery.reset()
check(!recovery.canRestart(now: 30, seeking: false), "cancellation prevents stale retry")
print("TrueHD spatial track, clock, and seek recovery policy checks passed")
