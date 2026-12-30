import AVFoundation
import AVKit
import UIKit

/// Optional AVKit playback for compatible containers. Runs instead of MPV,
/// never alongside its video/audio decoder. No app-side EQ, downmix or
/// forced passthrough; tvOS chooses the actual HDMI/audio representation.
@MainActor
final class NuvioNativeAudioPlayback: NSObject, AVPlayerViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
    enum Outcome { case ended, back, failed, replaced }
    let media: NativeStreamLink
    private let item: AVPlayerItem
    private let player: AVPlayer
    private let controller = AVPlayerViewController()
    private var observer: NSKeyValueObservation?
    private var notifications: [NSObjectProtocol] = []
    private var timeObserver: Any?
    private var timeout: DispatchWorkItem?
    private var selectionTask: Task<Void, Never>?
    private var finished = false
    private var started = false
    private let startAt: Double
    private let originalDuration: Double
    private let autoEnglish: Bool
    private let disableSubtitles: Bool
    var onProgress: ((Double, Double) -> Void)?
    var onFinish: ((Outcome, Double, Double) -> Void)?

    init(media: NativeStreamLink, startAt: Double, originalDuration: Double,
         autoEnglish: Bool, disableSubtitles: Bool) {
        self.media = media
        self.startAt = startAt.isFinite ? max(0, startAt) : 0
        self.originalDuration = originalDuration
        self.autoEnglish = autoEnglish
        self.disableSubtitles = disableSubtitles
        let playerItem = AVPlayerItem(url: media.url)
        item = playerItem
        player = AVPlayer(playerItem: playerItem)
        super.init()
        controller.player = player
        controller.delegate = self
        controller.modalPresentationStyle = .fullScreen
    }

    func present(from parent: UIViewController) {
        let center = NotificationCenter.default
        notifications.append(center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item, queue: .main) { [weak self] _ in DispatchQueue.main.async { self?.finish(.ended) } })
        notifications.append(center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item, queue: .main) { [weak self] _ in DispatchQueue.main.async { self?.finish(.failed) } })
        observer = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.statusChanged() }
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 12, preferredTimescale: 600),
            queue: .main) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, self.started, !self.finished else { return }
                    let (position, duration) = self.measurement()
                    self.onProgress?(position, duration)
                }
            }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.started else { return }
            self.finish(.failed)
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: work)
        parent.present(controller, animated: true) { [weak self] in
            self?.controller.presentationController?.delegate = self
        }
    }

    private func statusChanged() {
        guard !finished else { return }
        if item.status == .failed { finish(.failed); return }
        guard item.status == .readyToPlay, !started, selectionTask == nil else { return }
        // AVKit handles supported rendition selection. Choose only explicit
        // English Atmos options which AVFoundation reports as playable;
        // normal system selection stays authoritative otherwise.
        selectionTask = Task { @MainActor [weak self] in
            guard let self, !self.finished else { return }
            if self.autoEnglish,
               let group = try? await self.item.asset.loadMediaSelectionGroup(for: .audible),
               !Task.isCancelled, !self.finished {
                let candidate = group.options.first { option in
                    let lang = (option.extendedLanguageTag ?? "").lowercased()
                    let name = option.displayName.lowercased()
                    let english = lang == "en" || lang.hasPrefix("en-") || name.contains("english")
                    return option.isPlayable && english && NuvioImmersiveAudio.explicitlyAtmos(name)
                        && !name.contains("commentary") && !name.contains("description")
                }
                if let candidate { self.item.select(candidate, in: group) }
            }
            if self.disableSubtitles,
               let group = try? await self.item.asset.loadMediaSelectionGroup(for: .legible),
               !Task.isCancelled, !self.finished {
                self.item.select(nil, in: group)
            }
            guard !Task.isCancelled, !self.finished else { return }
            let duration = self.item.duration.seconds
            let target = duration.isFinite && duration > 0 ? min(self.startAt, max(0, duration - 1)) : self.startAt
            self.player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                toleranceBefore: CMTime(seconds: 0.5, preferredTimescale: 600),
                toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600)) { [weak self] ok in
                    DispatchQueue.main.async {
                        guard let self, !self.finished else { return }
                        if !ok && target > 2 { self.finish(.failed); return }
                        self.started = true
                        self.timeout?.cancel()
                        self.timeout = nil
                        self.player.play()
                    }
                }
        }
    }

    private func measurement() -> (Double, Double) {
        let seconds = player.currentTime().seconds
        let duration = item.duration.seconds
        // If the alternative player fails before the initial seek, don't
        // overwrite the original movie position with zero.
        let position = started && seconds.isFinite ? max(0, seconds) : startAt
        let length = duration.isFinite && duration > 0 ? duration : originalDuration
        return (position, length)
    }

    func stopForReplacement() { finish(.replaced) }

    func playerViewControllerDidEndDismissalTransition(_ playerViewController: AVPlayerViewController) {
        finish(.back, alreadyDismissed: true)
    }
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finish(.back, alreadyDismissed: true)
    }

    private func finish(_ outcome: Outcome, alreadyDismissed: Bool = false) {
        guard !finished else { return }
        finished = true
        let (position, duration) = measurement()
        timeout?.cancel()
        timeout = nil
        selectionTask?.cancel()
        selectionTask = nil
        observer = nil
        notifications.forEach { NotificationCenter.default.removeObserver($0) }
        notifications.removeAll()
        if let timeObserver { player.removeTimeObserver(timeObserver); self.timeObserver = nil }
        player.pause()
        player.replaceCurrentItem(with: nil)
        let callback = onFinish
        onFinish = nil
        onProgress = nil
        if !alreadyDismissed, controller.presentingViewController != nil {
            controller.dismiss(animated: true) { callback?(outcome, position, duration) }
        } else {
            callback?(outcome, position, duration)
        }
    }
}
