import AVFoundation
import CoreImage
import ImageIO
import QuartzCore
import UIKit

private final class RemoteSurface: UIView {
    weak var receiver: NativePlayerViewController?

    override var canBecomeFocused: Bool { true }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses { receiver?.remoteBegan(press.type) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses { receiver?.remoteEnded(press.type) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses { receiver?.remoteEnded(press.type) }
    }
}

/// Shared OLED-black playback action. tvOS standard filled UIButtons can
/// paint an opaque white focus plate over an otherwise black configuration.
/// Our custom focusable view preserves black and white in both focus states.
private final class OLEDActionButton: UIView {
    var onActivate: (() -> Void)?
    private let blackPill = UIView()
    private let caption = UILabel()

    override var canBecomeFocused: Bool { true }

    init(title: String, accessibility: String) {
        super.init(frame: .zero)
        isUserInteractionEnabled = true
        isAccessibilityElement = true
        backgroundColor = .clear
        accessibilityLabel = accessibility
        accessibilityTraits.insert(.button)

        blackPill.translatesAutoresizingMaskIntoConstraints = false
        blackPill.backgroundColor = UIColor(red: 0, green: 0, blue: 0, alpha: 1)
        blackPill.layer.cornerRadius = 30
        blackPill.layer.borderColor = UIColor.white.cgColor
        blackPill.layer.borderWidth = 0
        blackPill.isUserInteractionEnabled = false
        addSubview(blackPill)

        caption.translatesAutoresizingMaskIntoConstraints = false
        caption.text = title
        caption.font = .systemFont(ofSize: 27, weight: .semibold)
        caption.textColor = .white
        caption.textAlignment = .center
        caption.backgroundColor = .clear
        caption.isUserInteractionEnabled = false
        blackPill.addSubview(caption)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 200),
            heightAnchor.constraint(equalToConstant: 60),
            blackPill.leadingAnchor.constraint(equalTo: leadingAnchor),
            blackPill.trailingAnchor.constraint(equalTo: trailingAnchor),
            blackPill.topAnchor.constraint(equalTo: topAnchor),
            blackPill.bottomAnchor.constraint(equalTo: bottomAnchor),
            caption.leadingAnchor.constraint(equalTo: blackPill.leadingAnchor, constant: 18),
            caption.trailingAnchor.constraint(equalTo: blackPill.trailingAnchor, constant: -18),
            caption.centerYAnchor.constraint(equalTo: blackPill.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { return nil }

    override func didUpdateFocus(in context: UIFocusUpdateContext,
                                 with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        coordinator.addCoordinatedAnimations({
            // Preserve true OLED black in both focus states: only the subtle
            // white border and scale change, never the pill's fill or text.
            self.blackPill.backgroundColor = .black
            self.caption.textColor = .white
            self.blackPill.layer.borderWidth = self.isFocused ? 2 : 0
            self.transform = self.isFocused
                ? CGAffineTransform(scaleX: 1.045, y: 1.045) : .identity
        })
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if presses.contains(where: { $0.type == .select }) {
            onActivate?()
        } else {
            super.pressesBegan(presses, with: event)
        }
    }
}

/// Canvas-drawn transport symbols remain visible on sideloaded tvOS,
/// without depending on UIButton-disabled imagery or SF Symbol fonts.
private final class PlayerToolGlyph: UIView {
    enum Kind { case waveform, subtitles, info }
    let kind: Kind
    init(kind: Kind) {
        self.kind = kind
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) { return nil }
    override func draw(_ rect: CGRect) {
        let context = UIGraphicsGetCurrentContext()
        context?.saveGState()
        // The paths below use a 40pt coordinate system. Scale their actual
        // drawing coordinates when the glyph view shrinks so nothing is cut off.
        let scale = min(rect.width, rect.height) / 40
        context?.translateBy(x: rect.midX, y: rect.midY)
        context?.scaleBy(x: scale, y: scale)
        context?.translateBy(x: -20, y: -20)
        UIColor.white.setFill()
        UIColor.white.setStroke()
        switch kind {
        case .waveform:
            for (index, height) in [12, 22, 32, 22, 12].enumerated() {
                let h = CGFloat(height)
                UIBezierPath(roundedRect: CGRect(x: CGFloat(4 + index * 7),
                    y: 20 - h / 2, width: 4.5, height: h),
                    cornerRadius: 2.25).fill()
            }
        case .subtitles:
            let outline = UIBezierPath(roundedRect: CGRect(x: 3, y: 7, width: 34, height: 26),
                                       cornerRadius: 4)
            outline.lineWidth = 2.8
            outline.stroke()
            let lines = UIBezierPath()
            lines.move(to: CGPoint(x: 9, y: 18))
            lines.addLine(to: CGPoint(x: 18, y: 18))
            lines.move(to: CGPoint(x: 23, y: 18))
            lines.addLine(to: CGPoint(x: 31, y: 18))
            lines.move(to: CGPoint(x: 9, y: 25))
            lines.addLine(to: CGPoint(x: 22, y: 25))
            lines.move(to: CGPoint(x: 27, y: 25))
            lines.addLine(to: CGPoint(x: 31, y: 25))
            lines.lineWidth = 2.8
            lines.stroke()
        case .info:
            let ring = UIBezierPath(ovalIn: CGRect(x: 4, y: 4, width: 32, height: 32))
            ring.lineWidth = 2.8
            ring.stroke()
            UIBezierPath(ovalIn: CGRect(x: 18, y: 11, width: 4, height: 4)).fill()
            UIBezierPath(roundedRect: CGRect(x: 18.3, y: 19, width: 3.5, height: 11),
                         cornerRadius: 1.7).fill()
        }
        context?.restoreGState()
    }
}

/// A thin white indicator of frames actually written to thumbnail disk cache.
/// Keep this independent from the current-time progress fill: cached regions
/// may be before or after the playhead.
private final class CachedTimelineOverlay: UIView {
    var durationSeconds = 0.0
    var frameSlots: [Int] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }
    required init?(coder: NSCoder) { return nil }

    override func draw(_ rect: CGRect) {
        guard durationSeconds > 0, rect.width > 0, !frameSlots.isEmpty else { return }
        UIColor.white.withAlphaComponent(0.98).setFill()
        let widthPerBucket = CGFloat(2.0 / durationSeconds) * rect.width
        let tickWidth = max(1.3, widthPerBucket)
        let coverage = UIBezierPath()
        for second in frameSlots {
            let start = CGFloat(Double(second) / durationSeconds) * rect.width
            guard start >= 0, start < rect.width else { continue }
            coverage.append(UIBezierPath(rect: CGRect(x: start, y: 0,
                width: min(tickWidth, rect.width - start),
                height: rect.height)))
        }
        coverage.fill()
    }
}

/// Native TV player. The existing AVSampleBufferDisplayLayer/libmpv core owns
/// hardware decoding, DV P7->P8.1 conversion and matching the HDMI output.
/// UIView/CALayer transforms provide zoom + independent vertical stretch
/// without forcing DV content down mpv's tone-mapped video-zoom path.
final class NativePlayerViewController: UIViewController, MpvPlayerDelegate, UIGestureRecognizerDelegate {
    private var core: MpvPlayerCore?
    private let thumbs = SeekFrameService()
    private let historyHome = NuvioHistoryHomeView()
    private let resumeButton = OLEDActionButton(
        title: "Resume?", accessibility: "Resume playback from your saved position")
    private let skipIntroButton = OLEDActionButton(
        title: "Skip?", accessibility: "Skip intro")
    private var introWindow: NuvioIntroWindow?
    private var introLookupTask: Task<Void, Never>?
    private var skippedIntroForPlayback = false
    // Show Skip? once per episode, for five seconds from its first appearance.
    // This is separate from Resume?'s seven-second countdown.
    private var skipIntroOfferTimeout: DispatchWorkItem?
    private var hasOfferedSkipIntroForPlayback = false
    private var offeredResumePosition = 0.0
    // Cancelable seven-second prompt, counted from playback becoming usable.
    private var resumeOfferTimeout: DispatchWorkItem?
    private var lastHistorySnapshot = Date.distantPast
    private var pendingLink: NativeStreamLink?
    private var hasAppeared = false
    private var playbackGeneration = 0
    private var isPreparingPlayback = false
    private var waitingForFirstFrame = false
    private var displayNegotiationPending = false
    private var firstFrameTimeout: DispatchWorkItem?
    private var subtitleURLToLoad: URL?
    private var subtitleAlreadyRequested = false
    // An explicit menu selection must not be replaced by automatic subtitles.
    private var hasSelectedSubtitlesManually = false
    private let persistentSubtitlesKey = "Nuvio.PermanentlyDisableSubtitles"
    private var permanentlyDisableSubtitles: Bool {
        UserDefaults.standard.bool(forKey: persistentSubtitlesKey)
    }
    private var link: NativeStreamLink?
    private var clock: Timer?
    private var repeatTimer: Timer?
    private var thumbTimer: Timer?
    private var hideTimer: Timer?
    private var heldDirection = 0
    private var holdTickCount = 0
    private var isTouchScrubbing = false
    // Reuse cached images during touchpad motion, avoiding continuous
    // competing remote HEVC decodes while tvOS displays DV video.
    private var touchpadPreviewMode = false
    // Limit preview requests to roughly one per second during active
    // scrubbing. Unlike cache-only motion, this produces real live images;
    // unlike unrestricted per-pan decoding, it bounds decoder pressure.
    private var lastLiveTouchpadRequest = Date.distantPast
    private var lastBackgroundPreviewAttempt = Date.distantPast
    private var lastCaptureDuration = 0.0
    private var backgroundCaptureFailures = 0
    // Fallback uses the active mpv decoder, not a second network stream.
    private var backgroundNeedsSoftwareSnapshot = false
    private var backgroundSnapshotRequestID = 0
    private var lastPlaybackCapturedBucket: Int?
    private var lastCacheLookupBucket: Int?
    private var backgroundSnapshotsUnavailable = false
    private var playbackSnapshotInFlight = false
    // Only one small CoreImage output is created at a time. This captures
    // the already-presented Apple video frame without opening another codec.
    private let thumbnailImageContext = CIContext(options: [
        .useSoftwareRenderer: false
    ])
    private var lastConfirmedPauseAt: Date?
    // Locked transport is engaged by holding the left/right edge once.
    // Release keeps it running; further clicks cycle speed and direction.
    private var lockedSeekDirection = 0
    private var lockedSpeedIndex = 0
    private let lockedSeekSpeeds: [Double] = [8, 20, 50, 110, 240]
    private let lockedClickSteps: [Double] = [20, 50, 120, 240, 480]
    // Freeze the actual movie while an independent windowed preview moves.
    // Restore its earlier play state only when the target is committed/cancelled.
    private var resumeAfterLockedSeek = false
    private var holdActivationTimer: Timer?
    // Holding an arrow while a touchpad thumbnail preview is already open
    // should scrub that preview only, never switch into locked transport.
    private var previewArrowPress = false
    private var previewArrowHoldStarted = false
    private var previewArrowRepeatTimer: Timer?
    private var explicitChromeHidden = false

    private var targetSeconds: Double?
    private var currentSeconds: Double = 0
    private var totalSeconds: Double = 0
    private var zoom: CGFloat = 1
    private let savedVerticalStretchKey = "Nuvio.VerticalStretchPercent"
    private var verticalStretch: CGFloat = 1
    private let savedHorizontalStretchKey = "Nuvio.HorizontalStretchPercent"
    private var horizontalStretch: CGFloat = 1
    private var pendingResumePercent: Double?
    private var clarity: NuvioClarity = .off
    private var clarityGamma = ""
    private var claritySourceSize: CGSize?
    private var clarityAvailable: Bool {
        guard let size = claritySourceSize else { return false }
        return frameTapInstalled && sourceColorMetadataReady &&
            NuvioClarity.permits(gamma: clarityGamma, hdr: sourceIsHDR,
                dolbyVision: requiresNativeDolbyVision,
                width: Int(size.width), height: Int(size.height))
    }
    private var audioOutput = NuvioAudioOutput.system
    private var audioAutoQuality = true
    private var autoNativeDolby = true
    private var autoTrueHDAtmos = true
    private struct AutomaticSpatialAttempt {
        let generation: Int
        let request: Int
        let trueHDTrackID: String
        let nativeTrackID: String?
        let pcmTrackID: String?
        var activated = false
    }
    private var automaticSpatialAttempt: AutomaticSpatialAttempt?
    private var startupAudioRequest = 0
    /// Set only by automatic negotiation; restore normal PCM selection on failure.
    private var nativeDolbyFallbackTrackID: String?
    private var audioDelayMs = 0
    private var audioPreset = NuvioAudioPreset.original
    private var customMix = NuvioAudioMix()
    private enum SpatialPhase { case off, preparing, active }
    private var spatialPhase: SpatialPhase = .off
    private var spatialSession: (any NuvioSpatialSession)?
    private var spatialOperation = 0
    private var spatialPreparationID = 0
    private var spatialActivatedOnce = false
    private var spatialTrackID: String?
    private var spatialMuteInstalled = false
    /// The sidecar renders the original selected audio. MPV is video-only
    /// during TrueHD so it does not decode the same high-bitrate track twice.
    private var spatialPCMDisabled = false
    private var spatialSavedCacheSeconds: String?
    private var spatialAppliedCacheSeconds: Double?
    private var spatialReadAhead = NuvioSpatialReadAheadPolicy()
    private var spatialClockRestarts = NuvioSpatialClockRestartBudget()
    private var spatialHolding = false
    private var spatialRefillAwaitingPause = false
    private var spatialResumeAfterHold = false
    private var spatialSeekRecovery = NuvioSpatialSeekRecovery()
    // Audio can prime at the exact committed target while MPV lands video.
    // Never release the hold until the real video timestamp is verified.
    private var spatialWarmSeekTarget: Double?
    private var spatialWarmSeekStartedAt: Double?
    private var spatialMPVSeeking = false
    private var spatialCachePaused = false
    private var spatialLastUIUpdate: TimeInterval = 0
    private var spatialLastFailure: String?
    private var nativeDolbyRequested = false
    private var nativeDolbyVerified = false
    private var nativeDolbyOperation = 0
    private var pendingNativeMode: Bool?
    private var audioFilterVerified = false
    private var audioTrackMetadata: [String: [String: String]] = [:]
    private var audioSourceKnown = false
    private var immersiveSourcePossible = false
    private var audioSourceLayout = ""
    private var audioProperties: [String: String] = [:]
    private var audioMetadataRequest = 0
    private var audioMixRequest = 0
    private var audioMixBusy = false
    private var audioTrackChangeBusy = false
    private var pendingAudioTrackID: String?
    private var activeAudioFilter = ""
    private var audioMixFailed = false
    private var audioRouteObserver: NSObjectProtocol?
    private var lastAdaptiveLayout = ""
    private enum AudioPage { case main, tracks, presets, mix, equalizer, output, diagnostics, speakerTest }
    private var audioPage: AudioPage = .main
    private var speakerTestChannels = 6
    private var speakerTestPlayer: AVAudioPlayer?
    private var speakerTestWasPlaying = false
    private var speakerTestInProgress = false
    private var speakerTestGeneration = 0
    private var audioSettingsBusy = false
    private var audioSettingsMessage = ""
    private var audioTrackChoices: [TrackChoice] = []
    // Start each new video in Dolby Vision when available; this menu control
    // only changes the current stream's requested HDMI output dynamic range.
    private var dolbyVisionOutputEnabled = true
    // Picture adjustments use a black-matte-protecting YUV LUT for SDR
    // and opt-in HDR. Neutral settings and all Dolby Vision stay native.
    private var colorSaturation = 1.0
    private var colorContrast = 1.0
    private var colorBrightness = 1.0
    private var sourceColorMetadataReady = false
    private var sourceIsHDR = true
    private var sourceIsDolbyVision = false
    private var configuredNativeP5Preview = false
    // Sticky once seen for this movie. Video filters can temporarily change
    // decoded color metadata, but the original DV file must NEVER be allowed
    // to fall into an expensive 4K CPU-copy color adjustment path.
    private var originalIsDolbyVision = false
    private var originalDolbyVisionProfile: Int64 = 0
    private var pendingDolbyVisionOutputRestore = false
    private var requiresNativeDolbyVision: Bool {
        originalIsDolbyVision || sourceIsDolbyVision || (core?.doviProfile ?? 0) > 0
    }
    // The source being DV is not the same as requesting DV output. A DV
    // profile 7/8 HDR fallback may try the existing opt-in HDR10 filters.
    // Profile 5 has no standard HDR10 base and must stay protected.
    private var pictureFiltersBlockedByDolbyVision: Bool {
        requiresNativeDolbyVision
            && (dolbyVisionOutputEnabled || originalDolbyVisionProfile == 5)
    }
    // Explicit per-video opt-in: never auto-apply an experimental filter to
    // Dolby Vision or HDR during startup or across separate movies.
    private var experimentalHDRColorBoost = false
    // Vivid defaults ON and remembers the user's last choice between videos
    // and app launches. Color-format checks still prevent native Dolby Vision
    // and unapproved HDR from entering the software processing path.
    private var vividEnabled = NuvioVividPreferences.isEnabled()
    private var colorFilterInFlight = false
    private var colorCopyMode = false
    // Switching to CPU-accessible decoded frames can be expensive, so no
    // color processing starts automatically when a movie first opens.
    private var colorEffectRequestedForVideo = false
    private var colorFilterVerified = false
    private var colorFilterActive = false
    private var appliedVideoFilterSpec = ""
    private var colorFilterOperation = 0
    private var colorFilterTimer: Timer?
    private var colorFilterFailed = false
    private var panOriginSeconds: Double = 0
    // Detect actual turning of the touchpad pan path. A regular left/right
    // swipe has a steady heading; tracing a circle rotates that heading.
    private var panLastTranslation: CGPoint = .zero
    private var panLastHeading: Double?
    private var panTravelPoints: Double = 0
    private var panTurnRadians: Double = 0
    private var circularSeekActive = false
    private var panStartedWhilePlaying = false
    private var circularSeekOrigin = 0.0
    private var circularTurnOrigin = 0.0
    private var hasSelectedPreferredAudio = false
    private var currentPreviewSerial = 0
    private var lastPreviewRequestedBucket: Int?
    private var lastPreviewImageSecond: Int?
    private var seekCommitOperationID = 0
    private var playing = false
    private var showSettings = false
    private var selectedPictureControl = 0
    private var controlsVisible = true
    private enum ToolPanel { case none, picture, audio, subtitles, info }
    private enum TrackKind: String { case audio, sub }
    private struct TrackChoice {
        let id: String
        let caption: String
        let selected: Bool
        var value: String? = nil
    }
    private var toolPanel: ToolPanel = .none
    private var toolbarFocused = false
    private var toolbarIndex = 0
    private var trackChoices: [TrackChoice] = []
    private var choiceIndex = 0
    private var trackRefreshID = 0
    private var infoRows: [String] = []
    private var infoVideoRows: [String] = []
    private var infoVideoBitrate = "Not reported"
    private var infoValues: [String: String] = [:]
    private var infoPage: NuvioMediaInfoPage = .file
    private var infoScrollOffset = 0
    private var infoLastPropertyPoll: TimeInterval = 0
    private var infoLoadInFlight = false
    private var infoLoadedMode = ""
    private var infoLoadSerial = 0
    private var infoLastRefresh: TimeInterval = 0
    private var seekCommitTimer: Timer?
    // MPV takes time to acknowledge a remote keyframe seek. Pin the most
    // recently committed target while it catches up so another swipe cannot
    // accidentally start from the old playback position.
    private var committedSeekTarget: Double?
    private var committedSeekDate: Date?
    private var previewHideTimer: Timer?
    private var previewIsVisible = false
    // Reuse the single native mpv decoder for non-AVFoundation formats.
    // A screenshot of the original position stays over the movie while
    // the main decoder briefly visits the independently selected target.
    private let frozenVideo = UIImageView()
    private var mainFramePreviewOrigin: Double?
    private var mainFramePreviewBusy = false
    private var mainFramePreviewAwaitingSeek = false
    private var mainFramePreviewTarget: Int?
    private var mainFramePreviewPending: Int?
    private var mainFramePreviewGeneration = 0
    private var mainFramePreviewUnsupported = false
    // Browser/CDN URLs may play through mpv but reject separate byte-range
    // thumbnail readers. After one unsuccessful independent extraction, use
    // the already-active video decoder for subsequent previews instead.
    private var preferNativePreviewForUnindexedSource = false
    private var mainFramePreviewRestoreTarget: Double?
    private var mainFramePreviewResumeAfterRestore = false
    private let toolbar = UIStackView()
    private var toolbarButtons: [PlayerToolGlyph] = []
    private let trackPanel = UIView()
    private let trackTitle = UILabel()
    private var trackLabels: [UILabel] = []
    private var trackValueLabels: [UILabel] = []
    private var trackRowViews: [UIView] = []
    private let trackFooter = UILabel()

    private let remote = RemoteSurface()
    private let panel = UIView()
    private let titleLabel = UILabel()
    private let statusLabel = UILabel()
    private let progress = UIProgressView(progressViewStyle: .default)
    private let cachedTimeline = CachedTimelineOverlay()
    // Compact vertical playhead: slightly taller than the 5-point track.
    // Its center tracks the selected thumbnail or current playback position.
    private let playbackPositionMarker = UIView()
    private var playbackMarkerXConstraint: NSLayoutConstraint?
    private let cacheRateLabel = UILabel()
    private var lastCacheUIUpdate = Date.distantPast
    // Actual media-network rate, independent of JPEG thumbnail writes.
    private var videoInputRateMbps: Double?
    private var videoDiskCacheBytes: Double?
    private var lastVideoDiskCacheSampleAt: Date?
    private var videoDiskWriteRateMBps: Double?
    private var lastRangeCacheBytesWritten: UInt64?
    private var lastRangeCacheSampleAt: Date?
    private var rangeCacheWriteRateMBps = 0.0
    private var frameTapInstalled = false
    private let currentLabel = UILabel()
    private let endLabel = UILabel()
    private let filmStrip = UIStackView()
    // The floating preview tracks the played/scrubbed fraction of the
    // *actual laid-out* progress bar, not the width of the full screen.
    // Constrain the entire window inside the screen at timeline endpoints.
    private let seekPreviewWidth: CGFloat = 733 // Match the latest working IPA
    private var thumbnailCenterXConstraint: NSLayoutConstraint?
    private var frameViews: [UIImageView] = []
    private let instructionsLabel = UILabel()
    private let picturePanel = UIView()
    private let zoomLabel = UILabel()
    private let stretchLabel = UILabel()
    private let horizontalStretchLabel = UILabel()
    private let clarityLabel = UILabel()
    private let saturationLabel = UILabel()
    private let contrastLabel = UILabel()
    private let brightnessLabel = UILabel()
    private let hdrBoostLabel = UILabel()
    private let vividLabel = UILabel()
    private let dolbyVisionLabel = UILabel()
    private let colorStatusLabel = UILabel()
    private let idleLabel = UILabel()
    // Tiny translucent timestamp and spinner, placed together directly on
    // the lower-right of the thumbnail; absolutely no glass backdrop or box.
    private let seekTimeRow = UIStackView()
    private let seekTimeLabel = UILabel()
    // Only active for a thumbnail slot not yet cached.
    private let seekPreviewSpinner = UIActivityIndicatorView(style: .medium)
    private let previewLoadingLabel = UILabel()

    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        // A full-screen RemoteSurface was always first before, swallowing
        // Siri Remote Select and making both ordinary UIButtons unclickable.
        // The two action buttons share a vertical focus lane. Retain the
        // already focused action when the other becomes visible.
        if !skipIntroButton.isHidden && skipIntroButton.isFocused { return [skipIntroButton] }
        if !resumeButton.isHidden { return [resumeButton] }
        if !skipIntroButton.isHidden { return [skipIntroButton] }
        if link == nil, !historyHome.isHidden,
           !historyHome.preferredFocusEnvironments.isEmpty {
            return [historyHome]
        }
        return [remote]
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        buildUI()
        // Match mpvRx: an older in-flight keyframe may be displayed as the
        // last good picture while Rust fetches the newest selected position.
        // Do not stop the spinner or label this interim frame as an exact hit.
        thumbs.onInterimFrame = { [weak self] image, actualSecond in
            guard let self, self.previewIsVisible, self.link != nil else { return }
            self.frameViews.first?.image = image
            self.lastPreviewImageSecond = actualSecond
            self.filmStrip.alpha = 1
        }
        configureHistoryInterface()
        audioRouteObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let raw = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            if let raw, let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
               reason == .categoryChange || reason == .override { return }
            DispatchQueue.main.async { self?.audioRouteChanged() }
        }
        // If a previous launch died in the decoder, tell the user WHICH stage
        // was reached. Never persist, display or log the signed media URL.
        if let unfinished = PlayerStartupDiagnostics.unfinishedPhase {
            idleLabel.text = "NUVIO PLAYER\n\nLast playback stopped during: \(unfinished)\n\nTry opening a stream again. If the app closes, reopen it from the Home Screen to see the last stage."
            statusLabel.text = "Diagnostics: \(unfinished)"
        }
        // Pan handles paused scrub; swipe gestures handle silent 15-second
        // navigation while playing (and a larger thumbnail scrub if paused).
        let panGesture = UIPanGestureRecognizer(target: self, action: #selector(touchScrub(_:)))
        panGesture.cancelsTouchesInView = false
        panGesture.delegate = self
        remote.addGestureRecognizer(panGesture)
        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(remoteSwipe(_:)))
            swipe.direction = direction
            swipe.cancelsTouchesInView = false
            swipe.delegate = self
            // Do not also deliver a paused swipe after a pan scrub.
            swipe.require(toFail: panGesture)
            remote.addGestureRecognizer(swipe)
        }
        clock = Timer.scheduledTimer(timeInterval: 0.25, target: self, selector: #selector(refreshClock),
                                     userInfo: nil, repeats: true)
    }

    private func configureHistoryInterface() {
        historyHome.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(historyHome)
        NSLayoutConstraint.activate([
            historyHome.topAnchor.constraint(equalTo: view.topAnchor),
            historyHome.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            historyHome.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            historyHome.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        historyHome.onSelect = { [weak self] item in
            guard let self else { return }
            guard let media = NuvioPlaybackLibrary.shared.openLink(for: item) else {
                let alert = UIAlertController(title: "Source unavailable",
                    message: "Open this title again from Nuvio to refresh its stream link.",
                    preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                self.present(alert, animated: true)
                return
            }
            self.open(media)
        }
        historyHome.onRequestRemove = { [weak self] item in
            self?.confirmRecentRemoval(of: item)
        }

        // Use a custom focusable view instead of tvOS's filled UIButton:
        // the latter paints a white system focus plate over custom colors.
        resumeButton.translatesAutoresizingMaskIntoConstraints = false
        resumeButton.isHidden = true
        resumeButton.onActivate = { [weak self] in self?.acceptResume() }
        view.addSubview(resumeButton)
        skipIntroButton.translatesAutoresizingMaskIntoConstraints = false
        skipIntroButton.isHidden = true
        skipIntroButton.onActivate = { [weak self] in self?.acceptSkipIntro() }
        view.addSubview(skipIntroButton)
        NSLayoutConstraint.activate([
            // Two separate, vertically adjacent focus targets. Up/Down on
            // the Siri Remote switches between them when both are present.
            resumeButton.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -76),
            resumeButton.bottomAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -126),
            skipIntroButton.trailingAnchor.constraint(equalTo: resumeButton.trailingAnchor),
            skipIntroButton.bottomAnchor.constraint(equalTo: resumeButton.topAnchor, constant: -18)
        ])
        idleLabel.isHidden = true
    }

    /// Show only after mpv has produced a frame and HDMI display-mode
    /// negotiation has finished. The visible, focusable button gets seven
    /// seconds, not fifteen seconds of hidden/blocked startup time.
    private func offerResumeForSevenSeconds() {
        guard link != nil, let core else { return }
        if let percent = pendingResumePercent {
            let duration = core.duration > 0 ? core.duration : totalSeconds
            guard duration.isFinite, duration > 0 else { return }
            pendingResumePercent = nil
            offeredResumePosition = duration * percent / 100
        }
        guard offeredResumePosition >= 20 else { return }
        if core.duration > 0 { offeredResumePosition = min(offeredResumePosition, core.duration) }
        resumeOfferTimeout?.cancel()
        resumeButton.isHidden = false
        updateActionFocus()
        let generation = playbackGeneration
        let expiry = DispatchWorkItem { [weak self] in
            guard let self, self.playbackGeneration == generation else { return }
            self.dismissResumeOffer()
        }
        resumeOfferTimeout = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + 7.0, execute: expiry)
    }

    private func dismissResumeOffer() {
        resumeOfferTimeout?.cancel()
        resumeOfferTimeout = nil
        resumeButton.isHidden = true
        offeredResumePosition = 0
        pendingResumePercent = nil
        // Keep the remote unfocused if the other action is still visible.
        updateActionFocus()
    }

    @objc private func acceptResume() {
        guard !resumeButton.isHidden, offeredResumePosition >= 20,
              let playbackCore = core else { return }
        let seconds = offeredResumePosition
        deferSpatialPreparationForSeek()
        dismissResumeOffer()
        currentSeconds = seconds
        refreshLabels()
        playbackCore.commandAsync(["seek", String(format: "%.3f", seconds), "absolute"]) { _ in }
    }

    /// The full-screen RemoteSurface must not steal Select from either
    /// action. Show it again only after BOTH buttons have disappeared.
    private func updateActionFocus() {
        let anyActionVisible = !resumeButton.isHidden || !skipIntroButton.isHidden
        if link != nil { remote.isHidden = anyActionVisible }
        if !skipIntroButton.isHidden { view.bringSubviewToFront(skipIntroButton) }
        if !resumeButton.isHidden { view.bringSubviewToFront(resumeButton) }
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
    }

    private func clearIntroLookup() {
        introLookupTask?.cancel()
        introLookupTask = nil
        skipIntroOfferTimeout?.cancel()
        skipIntroOfferTimeout = nil
        hasOfferedSkipIntroForPlayback = false
        introWindow = nil
        skippedIntroForPlayback = false
        skipIntroButton.isHidden = true
    }

    private func startIntroLookup(for media: NativeStreamLink, generation: Int) {
        clearIntroLookup()
        guard let episode = media.episodeIdentity else {
            NSLog("[NuvioIntro] Skipped lookup: no selected-episode IMDb/season/episode identity")
            return
        }
        NSLog("[NuvioIntro] Looking up %@ S%dE%d",
              episode.imdbID, episode.season, episode.episode)
        introLookupTask = Task { [weak self] in
            let result = await NuvioIntroDB.lookup(episode)
            guard !Task.isCancelled, let self,
                  self.playbackGeneration == generation,
                  self.link?.episodeIdentity == episode else { return }
            self.introWindow = result
            if let result {
                NSLog("[NuvioIntro] Timing received start=%.1fs end=%.1fs",
                      result.startSec, result.endSec)
            } else {
                NSLog("[NuvioIntro] No verified intro timing available for selected episode")
            }
            self.refreshIntroOffer()
        }
    }

    /// Dismiss Skip? without affecting Resume? or its independent timeout.
    private func dismissSkipIntroOffer() {
        skipIntroOfferTimeout?.cancel()
        skipIntroOfferTimeout = nil
        guard !skipIntroButton.isHidden else { return }
        skipIntroButton.isHidden = true
        updateActionFocus()
    }

    /// Once the selected episode reaches its verified intro, display Skip?
    /// for five seconds. Polling must not restart the countdown or re-show it
    /// after expiry; seeking out of the intro hides it immediately.
    private func refreshIntroOffer() {
        let second = max(0, core?.timePos ?? currentSeconds)
        let isReady = link != nil && core != nil && !isPreparingPlayback &&
            !waitingForFirstFrame && !displayNegotiationPending
        let isInsideIntro = introWindow?.contains(second) ?? false
        let isWithinDuration = introWindow.map {
            totalSeconds <= 0 || $0.endSec < totalSeconds - 0.5
        } ?? false
        let eligible = isReady && !skippedIntroForPlayback &&
            isInsideIntro && isWithinDuration
        if !eligible {
            dismissSkipIntroOffer()
            return
        }
        guard !hasOfferedSkipIntroForPlayback else { return }
        hasOfferedSkipIntroForPlayback = true
        skipIntroButton.isHidden = false
        updateActionFocus()

        let generation = playbackGeneration
        let expiry = DispatchWorkItem { [weak self] in
            guard let self, self.playbackGeneration == generation else { return }
            self.dismissSkipIntroOffer()
        }
        skipIntroOfferTimeout = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: expiry)
    }

    private func acceptSkipIntro() {
        guard !skipIntroButton.isHidden, let window = introWindow,
              window.contains(core?.timePos ?? currentSeconds),
              core != nil else { return }
        skippedIntroForPlayback = true
        dismissSkipIntroOffer()
        targetSeconds = window.endSec
        // Use the existing guarded mpv seek/cancel path so Skip never races
        // an FFmpeg preview decode and cannot change HDR/DV or media cache.
        commitSeek(resumeAfter: playing, closeChrome: true)
    }

    private func saveHistorySnapshot(finishing: Bool = false) {
        guard let media = link, let playbackCore = core else { return }
        let position = mainFramePreviewOrigin ?? mainFramePreviewRestoreTarget ?? playbackCore.timePos
        let duration = playbackCore.duration > 0 ? playbackCore.duration : totalSeconds
        guard position.isFinite, duration.isFinite, position > 2, duration > 0 else { return }
        // Persist ONE small display card outside the per-video seek cache.
        let still = thumbs.cachedImage(second: Int(min(120, max(12, position))))
            ?? thumbs.cachedImage(second: 12)
            ?? thumbs.cachedImage(second: 36)
        NuvioPlaybackLibrary.shared.update(media, position: position,
            duration: duration, finished: finishing || position / duration >= 0.95,
            frame: still)
        lastHistorySnapshot = Date()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Progress-bar geometry depends on Safe Area and the trailing tools.
        // Read it after Auto Layout, including after display-mode changes.
        updateThumbnailHorizontalPosition()
    }

    /// Requires explicit confirmation; removing a Recent item never deletes
    /// the actual media or alters other saved playback positions.
    private func confirmRecentRemoval(of item: NuvioHistoryItem) {
        guard link == nil, !historyHome.isHidden,
              presentedViewController == nil,
              NuvioPlaybackLibrary.shared.items.contains(where: { $0.id == item.id })
        else { return }
        let alert = UIAlertController(
            title: "Remove from Recently Played?",
            message: "Remove \(item.title) from Recently Played? The movie or episode won't be deleted.",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Remove", style: .destructive) { [weak self] _ in
            guard let self else { return }
            let nextID = self.historyHome.focusTargetAfterRemoving(item.id)
            guard NuvioPlaybackLibrary.shared.removeRecentItem(id: item.id) else { return }
            self.historyHome.reload(preferredFocusID: nextID)
            self.remote.isHidden = !self.historyHome.preferredFocusEnvironments.isEmpty
            self.setNeedsFocusUpdate()
            self.updateFocusIfNeeded()
        })
        present(alert, animated: true)
    }

    // Recent tiles are real UIKit controls, not the playback RemoteSurface.
    // They handle Select themselves; Back still returns to Nuvio.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if link == nil, presses.contains(where: { $0.type == .menu }) {
            returnToNuvio()
            return
        }
        super.pressesBegan(presses, with: event)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
        // Don't initialize a new AVSampleBufferDisplayLayer / mpv VO while
        // tvOS is still attaching the root controller to a scene window.
        if let pendingLink {
            self.pendingLink = nil
            DispatchQueue.main.async { [weak self] in self?.open(pendingLink) }
        }
    }

    /// The scene delegate may receive the deep link before the first on-screen
    /// frame. Hold it until viewDidAppear and avoid launching two MPV contexts
    /// simultaneously if tvOS repeats the same URL callback.
    func open(_ media: NativeStreamLink) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.open(media) }
            return
        }
        stopSpeakerTest(resume: false)
        guard hasAppeared, isViewLoaded, view.window != nil else {
            pendingLink = media
            loadViewIfNeeded()
            return
        }
        pendingLink = nil
        guard !isPreparingPlayback else {
            // Store the newest link for when startup completes instead of
            // tearing down a partially initialized native decoder.
            pendingLink = media
            return
        }
        if link != nil { saveHistorySnapshot() }
        stopSpatialAudio(message: "", resumeHeld: false)
        spatialMPVSeeking = false
        spatialCachePaused = false
        spatialLastFailure = nil
        isPreparingPlayback = true
        historyHome.isHidden = true
        clearIntroLookup()
        resumeOfferTimeout?.cancel()
        resumeOfferTimeout = nil
        resumeButton.isHidden = true
        remote.isHidden = false
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
        lastHistorySnapshot = .distantPast
        // Turn off the old renderer hook before its core is disposed.
        NuvioFrameTapStop()
        frameTapInstalled = false
        stopPreviewArrowHold()
        heldDirection = 0
        lockedSeekDirection = 0
        lockedSpeedIndex = 0
        resumeAfterLockedSeek = false
        holdActivationTimer?.invalidate()
        holdActivationTimer = nil
        holdTickCount = 0
        isTouchScrubbing = false
        touchpadPreviewMode = false
        lastLiveTouchpadRequest = .distantPast
        lastBackgroundPreviewAttempt = .distantPast
        lastCacheUIUpdate = .distantPast
        videoInputRateMbps = nil
        videoDiskCacheBytes = nil
        lastVideoDiskCacheSampleAt = nil
        videoDiskWriteRateMBps = nil
        lastRangeCacheBytesWritten = nil
        lastRangeCacheSampleAt = nil
        rangeCacheWriteRateMBps = 0
        cachedTimeline.frameSlots = []
        cachedTimeline.durationSeconds = 0
        cachedTimeline.setNeedsDisplay()
        cacheRateLabel.text = "VIDEO — Mb/s  ·  DISK — MB/s"
        explicitChromeHidden = false
        lastCaptureDuration = 0
        backgroundCaptureFailures = 0
        backgroundNeedsSoftwareSnapshot = false
        backgroundSnapshotRequestID += 1
        lastPlaybackCapturedBucket = nil
        lastCacheLookupBucket = nil
        backgroundSnapshotsUnavailable = false
        playbackSnapshotInFlight = false
        lastConfirmedPauseAt = nil
        mainFramePreviewOrigin = nil
        mainFramePreviewBusy = false
        mainFramePreviewAwaitingSeek = false
        mainFramePreviewTarget = nil
        mainFramePreviewPending = nil
        mainFramePreviewGeneration += 1
        mainFramePreviewUnsupported = false
        preferNativePreviewForUnindexedSource = false
        mainFramePreviewRestoreTarget = nil
        frozenVideo.isHidden = true
        frozenVideo.image = nil
        circularSeekActive = false
        panStartedWhilePlaying = false
        hasSelectedPreferredAudio = false
        seekCommitOperationID += 1
        displayNegotiationPending = false
        lastPreviewRequestedBucket = nil
        lastPreviewImageSecond = nil
        repeatTimer?.invalidate()
        repeatTimer = nil
        waitingForFirstFrame = true
        subtitleAlreadyRequested = false
        hasSelectedSubtitlesManually = false
        firstFrameTimeout?.cancel()
        firstFrameTimeout = nil
        playbackGeneration += 1
        let generation = playbackGeneration
        PlayerStartupDiagnostics.mark("handoff-received")

        // New media gets a clean, bounded in-memory thumbnail session.
        thumbs.prepare(url: media.url)
        previewHideTimer?.invalidate()
        previewIsVisible = false
        filmStrip.alpha = 0
        seekTimeRow.alpha = 0
        link = media
        startIntroLookup(for: media, generation: generation)
        let remembered = NuvioPlaybackLibrary.shared.item(for: media)?.position ?? 0
        pendingResumePercent = media.resumeSeconds > 0 ? nil : media.resumePercent
        // A paired Nuvio timestamp is authoritative over an older local card.
        offeredResumePosition = media.companionSession != nil && media.resumeSeconds > 0
            ? media.resumeSeconds : max(media.resumeSeconds, remembered)
        NuvioPlaybackLibrary.shared.opened(media)
        // Do not display the offer while the hardware decoder or HDMI mode
        // is still starting. It becomes actionable only after playback starts.
        frameViews.first?.image = nil
        seekPreviewSpinner.stopAnimating()
        previewLoadingLabel.isHidden = true
        titleLabel.text = ""
        idleLabel.isHidden = true
        showSettings = false
        picturePanel.isHidden = true
        zoom = 1
        let savedStretchPercent = UserDefaults.standard.object(forKey: savedVerticalStretchKey) as? Int ?? 100
        verticalStretch = CGFloat(max(50, min(200, savedStretchPercent))) / 100
        let savedHorizontal = UserDefaults.standard.object(forKey: savedHorizontalStretchKey) as? Int ?? 100
        horizontalStretch = CGFloat(max(50, min(200, savedHorizontal))) / 100
        clarity = .off
        clarityGamma = ""

        claritySourceSize = nil
        audioOutput = NuvioAudioOutput(rawValue: UserDefaults.standard.integer(forKey: "Nuvio.AudioOutput")) ?? .system
        audioAutoQuality = UserDefaults.standard.object(forKey: "Nuvio.AutoAudioQuality") as? Bool ?? true
        autoNativeDolby = UserDefaults.standard.object(forKey: "Nuvio.AutoNativeDolby") as? Bool ?? true
        autoTrueHDAtmos = UserDefaults.standard.object(forKey: "Nuvio.AutoTrueHDAtmos") as? Bool ?? true
        automaticSpatialAttempt = nil
        startupAudioRequest += 1
        nativeDolbyFallbackTrackID = nil
        audioDelayMs = 0
        audioPreset = NuvioAudioPreset(rawValue: UserDefaults.standard.integer(forKey: "Nuvio.AudioPreset")) ?? .original
        customMix = NuvioAudioMix.loadCustom()
        nativeDolbyRequested = false
        nativeDolbyVerified = false
        nativeDolbyOperation += 1
        pendingNativeMode = nil
        audioFilterVerified = false
        audioTrackMetadata = [:]
        audioSourceKnown = false
        immersiveSourcePossible = false
        audioSourceLayout = ""
        audioProperties = [:]
        audioMetadataRequest += 1
        audioMixRequest += 1
        audioMixBusy = false
        audioTrackChangeBusy = false
        pendingAudioTrackID = nil
        activeAudioFilter = ""
        audioMixFailed = false
        lastAdaptiveLayout = audioOutputValue(audioOutput)
        audioPage = .main
        audioSettingsBusy = false
        audioSettingsMessage = ""
        audioTrackChoices = []
        dolbyVisionOutputEnabled = true
        pendingDolbyVisionOutputRestore = false
        // Restore previous adjustments without modifying media until
        // SDR/HDR metadata has been checked for this new stream.
        colorSaturation = (UserDefaults.standard.object(forKey: "Nuvio.ColorSaturation") as? Double)
            .map { min(1.50, max(0.60, $0)) } ?? 1.0
        colorContrast = (UserDefaults.standard.object(forKey: "Nuvio.ColorContrast") as? Double)
            .map { min(1.40, max(0.70, $0)) } ?? 1.0
        colorBrightness = (UserDefaults.standard.object(forKey: "Nuvio.ColorBrightness") as? Double)
            .map { min(1.50, max(0.70, $0)) } ?? 1.0
        sourceColorMetadataReady = false
        sourceIsHDR = true
        sourceIsDolbyVision = false
        configuredNativeP5Preview = false
        originalIsDolbyVision = false
        originalDolbyVisionProfile = 0
        experimentalHDRColorBoost = false
        // Restore the saved preference, not an unconditional per-video OFF.
        // The filter activates only after the format check confirms SDR or
        // after the user explicitly opts in to experimental HDR processing.
        vividEnabled = NuvioVividPreferences.isEnabled()
        colorFilterActive = false
        appliedVideoFilterSpec = ""

        colorFilterInFlight = false
        colorCopyMode = false
        colorEffectRequestedForVideo = false
        colorFilterVerified = false
        colorFilterFailed = false
        colorFilterOperation += 1
        colorFilterTimer?.invalidate()
        colorFilterTimer = nil
        toolPanel = .none
        toolbarFocused = false
        trackPanel.isHidden = true
        toolbarIndex = 0
        targetSeconds = nil
        committedSeekTarget = nil
        committedSeekDate = nil
        currentSeconds = 0
        totalSeconds = 0
        statusLabel.text = "Preparing video decoder…"
        showPanel()

        // A short delay gives the scene's window and display link a chance
        // to attach before the native AVFoundation renderer initializes.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.preparePlayback(media, generation: generation)
        }
    }

    private func preparePlayback(_ media: NativeStreamLink, generation: Int) {
        guard playbackGeneration == generation, let window = view.window else {
            isPreparingPlayback = false
            showHandoffError("TV window is not ready for playback")
            return
        }
        core?.dispose()
        core = nil

        PlayerStartupDiagnostics.mark("mpv-core-creation")
        let newCore = MpvPlayerCore()
        newCore.delegate = self

        // P7 -> P8.1 mode is applied before MPV initializes.
        // auto also preserves the patched profile conversion behavior;
        // defer display criteria changes until the stream is decoded.
        newCore.setDvConversionMode("dv81")
        // Always begin a new stream with its native Dolby Vision output allowed.
        newCore.setDolbyVisionOutputAllowed(true)

        PlayerStartupDiagnostics.mark("mpv-initialize")
        guard newCore.initialize(in: window) else {
            isPreparingPlayback = false
            PlayerStartupDiagnostics.clear()
            showHandoffError("Native MPV video decoder failed to initialize")
            return
        }

        PlayerStartupDiagnostics.mark("mpv-initialized")
        // Required for MpvPlayerCore's cached timePos/duration. Unlike Plezy
        // Flutter's player plugin, this standalone app never subscribed.
        // Without these observers both caches permanently read 0, so every
        // seek calculates from the start of the movie. This is the root cause.
        newCore.observeProperty("time-pos", format: "double")
        newCore.observeProperty("duration", format: "double")
        newCore.observeProperty("pause", format: "flag")
        newCore.observeProperty("aid", format: "string")
        newCore.observeProperty("seeking", format: "flag")
        newCore.observeProperty("paused-for-cache", format: "flag")
        // Do not enable full captions by default. Select only a forced
        // English track after the media publishes its subtitle tracks.
        newCore.setProperty("sid", value: "no")
        core = newCore
        if audioOutput != .system {
            newCore.setPropertyAsync("audio-channels", value: audioOutputValue(audioOutput)) { [weak self, weak newCore] result in
                guard let self, let newCore, self.core === newCore else { return }
                if case .failure = result {
                    self.audioOutput = .system
                    self.audioSettingsMessage = "Output not supported; using system auto"
                    newCore.setProperty("audio-channels", value: NuvioAudioOutput.system.mpvValue)
                }
            }
        }
        // Observe the AVFoundation renderer's *input* samples, not its
        // displayedPixelBuffer() output (nil on some tvOS hardware paths).
        // This takes an occasional already-decoded SDR/HDR/DV frame without
        // a second FFmpeg decoder or a second download.
        if #available(tvOS 17.0, *),
           let layer = newCore.videoLayer {
            let renderer = layer.sampleBufferRenderer
            // The native tap delivers on its private image-conversion queue.
            // Capture only this thread-safe cache service, never the player
            // controller or UIKit state: revealing the progress bar must not
            // delay frame persistence on the main thread. The tap's own
            // generation check stops callbacks from superseded playback.
            let captureCache = thumbs
            frameTapInstalled = NuvioFrameTapStart(layer, renderer) {
                image, second in
                captureCache.cachePlaybackFrame(image, second: Int(second))
            }
        }
        if !frameTapInstalled {
            NSLog("[NuvioCache] Cannot intercept AVFoundation video renderer")
        }
        // mpv's default screenshot path expects a GPU VO; our tvOS video
        // renders through AVSampleBufferDisplayLayer. A software screenshot
        // fallback is required whenever no displayed CVPixelBuffer is
        // exposed (e.g. certain compressed/HDR presentation paths).
        newCore.setProperty("screenshot-sw", value: "yes")
        newCore.setVisible(true)
        newCore.updateFrame()
        applyPictureTransform()
        playing = false
        isPreparingPlayback = false
        subtitleURLToLoad = media.subtitle
        statusLabel.text = "Opening paused; waiting for the first frame…"
        showPanel()

        // The original Plezy tvOS flow opens paused, displays one decoded
        // frame, allows AVDisplayManager's format/rate switch to settle, then
        // resumes. Running audio/video through the HDMI blank at open was
        // not safe; do not bypass that first-frame gate.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { [weak self, weak newCore] in
            guard let self,
                  self.playbackGeneration == generation,
                  self.core === newCore,
                  let newCore else { return }
            PlayerStartupDiagnostics.mark("mpv-pause-before-load")
            newCore.setPropertyAsync("pause", value: "yes") { [weak self, weak newCore] result in
                guard let self,
                      self.playbackGeneration == generation,
                      self.core === newCore,
                      let newCore else { return }
                if case .failure(let error) = result {
                    self.waitingForFirstFrame = false
                    self.showHandoffError("Could not prepare paused playback: \(error.localizedDescription)")
                    return
                }
                self.loadInitialMedia(media, core: newCore, generation: generation)
            }
        }
    }


    private func loadInitialMedia(_ media: NativeStreamLink, core: MpvPlayerCore, generation: Int) {
        guard playbackGeneration == generation, self.core === core else { return }
        PlayerStartupDiagnostics.mark("mpv-loadfile-request-paused")
        let watchdog = DispatchWorkItem { [weak self, weak core] in
            guard let self, let core,
                  self.playbackGeneration == generation,
                  self.core === core, self.waitingForFirstFrame else { return }
            // A file that never publishes a first frame must not be held
            // indefinitely. The viewer can attempt manual Play to test it.
            self.statusLabel.text = "Waiting for video frame timed out. Press Play to try resuming."
            PlayerStartupDiagnostics.mark("mpv-first-frame-timeout")
            self.showPanel()
        }
        firstFrameTimeout?.cancel()
        firstFrameTimeout = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: watchdog)
        core.commandAsync(["loadfile", media.url.absoluteString, "replace"]) { [weak self] result in
            guard let self, self.playbackGeneration == generation else { return }
            switch result {
            case .success:
                // This confirms only that mpv accepted the file command.
                // It is not proof the decoder has presented a frame.
                if self.waitingForFirstFrame {
                    PlayerStartupDiagnostics.mark("mpv-loadfile-accepted-paused")
                }
            case .failure(let error):
                self.firstFrameTimeout?.cancel()
                self.waitingForFirstFrame = false
                PlayerStartupDiagnostics.clear()
                self.showHandoffError("Unable to open the video: \(error.localizedDescription)")
            }
        }
    }

    private func finishDisplayNegotiation() {
        guard waitingForFirstFrame, let core else { return }
        displayNegotiationPending = true
        waitingForFirstFrame = false
        firstFrameTimeout?.cancel()
        firstFrameTimeout = nil
        let generation = playbackGeneration
        PlayerStartupDiagnostics.mark("mpv-waiting-for-hdmi-switch")
        statusLabel.text = "Matching display and settling HDMI…"
        showPanel()

        // The native MPV core updates AVDisplayManager from the decoded
        // frame in MPV_EVENT_PLAYBACK_RESTART. Let its display-mode switch
        // finish before unpausing. This mirrors Plezy's Dart startup gate.
        core.awaitDisplayModeSwitch(extraDelayMs: 250) { [weak self, weak core] in
            guard let self, let core,
                  self.playbackGeneration == generation, self.core === core else { return }
            PlayerStartupDiagnostics.mark("mpv-display-matched")
            self.statusLabel.text = "Starting playback…"
            core.setPropertyAsync("pause", value: "no") { [weak self] result in
                guard let self, self.playbackGeneration == generation else { return }
                switch result {
                case .success:
                    self.displayNegotiationPending = false
                    self.playing = true
                    // Arm decoded-frame capture immediately when mpv begins
                    // playback. Do not wait for a UI chrome/clock refresh.
                    NuvioFrameTapSetPaused(false)
                    NuvioFrameTapSetPlaybackSecond(Int64(max(0, core.timePos)))
                    PlayerStartupDiagnostics.mark("mpv-unpaused-after-display-switch")
                    // This is a startup breadcrumb, not a permanent error.
                    // Once playback settles, clear it so a later tvOS
                    // termination is not falsely blamed on the HDMI switch.
                    let startedCore = core
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self, weak startedCore] in
                        guard let self, let startedCore,
                              self.core === startedCore,
                              self.playbackGeneration == generation,
                              !self.waitingForFirstFrame else { return }
                        PlayerStartupDiagnostics.clear()
                    }
                    self.statusLabel.text = ""
                    self.showPanel()
                    self.offerResumeForSevenSeconds()
                    self.scheduleAudioMetadata()
                    // Defer subtitles until after the video is running.
                    if self.permanentlyDisableSubtitles {
                        core.setProperty("sid", value: "no")
                    } else {
                        self.attachInitialSubtitleIfAvailable()
                        self.scheduleForcedEnglishSubtitleSelection()
                    }
                    self.scheduleStartupAudioSelection()
                    self.showPanel()
                case .failure(let error):
                    self.displayNegotiationPending = false
                    self.showHandoffError("Playback could not resume: \(error.localizedDescription)")
                }
            }
        }
    }

    private func attachInitialSubtitleIfAvailable() {
        guard !permanentlyDisableSubtitles,
              !subtitleAlreadyRequested, let subtitleURLToLoad, let core else { return }
        subtitleAlreadyRequested = true
        let generation = playbackGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self, weak core] in
            guard let self, let core,
                  self.playbackGeneration == generation, self.core === core else { return }
            core.commandAsync(["sub-add", subtitleURLToLoad.absoluteString, "select"]) { [weak self] result in
                guard let self, self.playbackGeneration == generation else { return }
                if case .failure = result {
                    self.statusLabel.text = "Playing (external subtitles could not load)"
                }
            }
        }
    }

    // Select a supplied forced English subtitle track for foreign-language
    // dialogue; this does not do live audio recognition or translation.
    private func scheduleForcedEnglishSubtitleSelection(after delay: TimeInterval = 1.2,
                                                        retriesRemaining: Int = 2) {
        guard let subtitleCore = core, !permanentlyDisableSubtitles,
              !hasSelectedSubtitlesManually, subtitleURLToLoad == nil else { return }
        let generation = playbackGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak subtitleCore] in
            guard let self, let subtitleCore, self.core === subtitleCore,
                  self.playbackGeneration == generation,
                  !self.permanentlyDisableSubtitles, !self.hasSelectedSubtitlesManually,
                  self.subtitleURLToLoad == nil else { return }
            subtitleCore.getPropertyAsync("track-list/count") { [weak self, weak subtitleCore] result in
                guard let self, let subtitleCore, self.core === subtitleCore,
                      self.playbackGeneration == generation,
                      !self.permanentlyDisableSubtitles, !self.hasSelectedSubtitlesManually,
                      self.subtitleURLToLoad == nil else { return }
                let count = min(96, max(0, Int((try? result.get()) ?? "") ?? 0))
                guard count > 0 else {
                    if retriesRemaining > 0 {
                        self.scheduleForcedEnglishSubtitleSelection(after: 2.0,
                                                                    retriesRemaining: retriesRemaining - 1)
                    }
                    return
                }
                let keys = ["type", "id", "lang", "title", "forced"]
                var tracks = Array(repeating: [String: String](), count: count)
                let group = DispatchGroup()
                for index in 0..<count {
                    for key in keys {
                        group.enter()
                        subtitleCore.getPropertyAsync("track-list/\(index)/\(key)") { result in
                            if case .success(let value) = result, let value {
                                tracks[index][key] = value
                            }
                            group.leave()
                        }
                    }
                }
                group.notify(queue: .main) { [weak self, weak subtitleCore] in
                    guard let self, let subtitleCore, self.core === subtitleCore,
                          self.playbackGeneration == generation,
                          !self.permanentlyDisableSubtitles, !self.hasSelectedSubtitlesManually,
                          self.subtitleURLToLoad == nil else { return }
                    var bestID: String?
                    var bestScore = Int.min
                    for track in tracks where track["type"] == "sub" {
                        guard let id = track["id"], !id.isEmpty else { continue }
                        let language = (track["lang"] ?? "").trimmingCharacters(
                            in: .whitespacesAndNewlines).lowercased()
                        let title = (track["title"] ?? "").lowercased()
                        let englishLanguage = language == "en" || language == "eng" ||
                            language == "english" || language.hasPrefix("en-") ||
                            language.hasPrefix("en_")
                        let english = englishLanguage || title.contains("english")
                        let forcedFlag = ["yes", "true", "1"].contains(
                            (track["forced"] ?? "").lowercased())
                        let forcedTitle = title.contains("forced") ||
                            title.contains("foreign parts") ||
                            title.contains("foreign dialogue") ||
                            title.contains("non-english only") ||
                            title.contains("signs & songs") ||
                            title.contains("signs and songs")
                        guard english && (forcedFlag || forcedTitle) else { continue }
                        let score = (forcedFlag ? 100 : 50) + (englishLanguage ? 10 : 0)
                        if score > bestScore {
                            bestScore = score
                            bestID = id
                        }
                    }
                    // Never enable full English captions as a fallback.
                    subtitleCore.setProperty("sid", value: bestID ?? "no")
                    if let bestID {
                        NSLog("[NuvioSubs] Auto-selected forced English subtitle track %@", bestID)
                    } else if retriesRemaining > 0 {
                        // Some streams reveal embedded subtitle tracks late.
                        self.scheduleForcedEnglishSubtitleSelection(after: 2.0,
                                                                    retriesRemaining: retriesRemaining - 1)
                    }
                }
            }
        }
    }

    func showHandoffError(_ text: String) {
        statusLabel.text = text
        idleLabel.isHidden = true
        panel.isHidden = false
        showPanel()
        NSLog("[NuvioNative] Playback error (URL redacted)")
    }

    func onPropertyChange(name: String, value: Any?, sourceId: Int64?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch name {
            case "aid":
                if self.spatialPhase != .off, let expected = self.spatialTrackID,
                   let actual = value as? String {
                    let disabled = ["no", "0", "-1"].contains(actual.lowercased())
                    if self.spatialPCMDisabled && disabled { return }
                    if actual != expected {
                        self.stopSpatialAudio(message: "Audio track changed; returned to PCM.")
                    }
                }
                self.scheduleAudioMetadata()
            case "seeking":
                self.spatialMPVSeeking = (value as? NSNumber)?.boolValue ?? false
                if self.spatialMPVSeeking || self.spatialSeekRecovery.pending {
                    self.deferSpatialPreparationForSeek()
                }
            case "paused-for-cache":
                self.spatialCachePaused = (value as? NSNumber)?.boolValue ?? false
                if self.spatialCachePaused { self.spatialSession?.suspend() }
            case "duration":
                if let n = value as? NSNumber, n.doubleValue.isFinite {
                    self.totalSeconds = max(0, n.doubleValue)
                    if self.pendingResumePercent != nil && !self.waitingForFirstFrame &&
                        !self.displayNegotiationPending && self.playing {
                        self.offerResumeForSevenSeconds()
                    }
                }
            case "time-pos":
                if self.targetSeconds == nil, self.committedSeekTarget == nil,
                   let n = value as? NSNumber {
                    self.currentSeconds = max(0, n.doubleValue)
                }
                // Mpv's decoded-frame clock is independent of the Siri Remote
                // seek UI. Feed the renderer hook directly from mpv progress
                // events; the hook extrapolates between events using monotonic
                // host time if the tvOS UI timer becomes delayed.
                if self.frameTapInstalled,
                   let n = value as? NSNumber,
                   n.doubleValue.isFinite && n.doubleValue >= 0 {
                    NuvioFrameTapSetPlaybackSecond(Int64(n.doubleValue))
                }
            case "pause":
                if let n = value as? NSNumber { self.playing = !n.boolValue }
                else if let s = value as? String { self.playing = s != "yes" }
                // A paused renderer has no advancing movie clock. Stop
                // extrapolating until mpv confirms normal playback again.
                // UI timer ticks cannot inadvertently reactivate it.
                NuvioFrameTapSetPaused(!self.playing)
                if self.playing, let playingCore = self.core {
                    NuvioFrameTapSetPlaybackSecond(
                        Int64(max(0, playingCore.timePos)))
                }
                // This is the observed mpv state, rather than the optimistic
                // pause intent cached as soon as setProperty was issued.
                if self.playing {
                    self.lastConfirmedPauseAt = nil
                } else {
                    self.lastConfirmedPauseAt = Date()
                }
                // Pause observations arrive asynchronously from mpv.
                // Force the stats overlay off on RESUME, even if the old
                // controls/hide timer have not been refreshed yet.
                if self.playing {
                    self.cacheRateLabel.isHidden = true
                }
            default: break
            }
        }
    }

    func onEvent(name: String, data: [String: Any]?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch name {
            case "start-file":
                PlayerStartupDiagnostics.mark("mpv-start-file")
                self.statusLabel.text = "Opening media container…"
            case "file-loaded":
                PlayerStartupDiagnostics.mark("mpv-file-loaded-paused")
                self.statusLabel.text = "Video loaded; waiting for first frame…"
                // Read color metadata only after playback-restart, when mpv
                // has decoded a frame and populated DV/HDR signal caches.
            case "playback-restart":
                // Native single-decoder preview frame is now ready. Do not
                // pull an image before mpv has actually decoded the target.
                if self.mainFramePreviewAwaitingSeek,
                   let target = self.mainFramePreviewTarget {
                    let measured = (data?["positionSeconds"] as? NSNumber)?.doubleValue
                        ?? self.core?.timePos ?? -1
                    if measured.isFinite && abs(measured - Double(target)) <= 5 {
                        self.mainFramePreviewAwaitingSeek = false
                        // mpv's playback-restart can precede the actual
                        // AVSampleBufferDisplayLayer presentation. Allow
                        // the hardware renderer to publish the new frame,
                        // otherwise a previous GOP image is captured.
                        let generation = self.mainFramePreviewGeneration
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                            guard let self, generation == self.mainFramePreviewGeneration,
                                  self.mainFramePreviewBusy,
                                  self.mainFramePreviewTarget == target else { return }
                            self.captureNativePreviewTarget(target, generation: generation)
                        }
                    }
                }
                if let restore = self.mainFramePreviewRestoreTarget {
                    let measured = (data?["positionSeconds"] as? NSNumber)?.doubleValue
                        ?? self.core?.timePos ?? -1
                    if measured.isFinite && abs(measured - restore) <= 5 {
                        self.finishNativePreviewRestore()
                    }
                }
                // MPV only emits playback-restart after it has decoded at
                // the new position. It is the authoritative point to release
                // our temporary seek pin, even with a nearby keyframe seek.
                if let destination = self.committedSeekTarget,
                   let measured = (data?["positionSeconds"] as? NSNumber)?.doubleValue,
                   measured.isFinite,
                   abs(measured - destination) <= 4.5 {
                    // Multiple 15s clicks can queue several MPV seeks. Do
                    // not release the target pin for an older restart event;
                    // that's what made later clicks jump toward 0 again.
                    self.committedSeekTarget = nil
                    self.committedSeekDate = nil
                    self.currentSeconds = max(0, measured)
                    self.refreshLabels()
                    if self.spatialPhase != .off { self.refreshSpatialAudio() }
                }
                if self.waitingForFirstFrame {
                    PlayerStartupDiagnostics.mark("mpv-first-frame-ready")
                    self.applyPictureTransform()
                    self.checkColorSourceMetadata()
                    self.finishDisplayNegotiation()
                } else {
                    // Subsequent playback-restart events also occur after
                    // seeking. Do not restart the initial-display gate.
                    self.applyPictureTransform()
                }
            case "end-file":
                self.startupAudioRequest += 1
                self.nativeDolbyOperation += 1
                self.nativeDolbyFallbackTrackID = nil
                self.stopSpatialAudio(message: "", resumeHeld: false)
                if self.waitingForFirstFrame {
                    self.waitingForFirstFrame = false
                    self.firstFrameTimeout?.cancel()
                }
                // Real mpv END_FILE is different from tvOS terminating the
                // app. Surface the reason even if this was mid-movie, rather
                // than displaying only the stale startup breadcrumb.
                let reason = (data?["reason"] as? NSNumber)?.intValue ?? -1
                let message = data?["message"] as? String
                if self.previewIsVisible || self.targetSeconds != nil {
                    PlayerStartupDiagnostics.mark("mpv-end-file-during-preview-reason-\(reason)")
                    self.statusLabel.text = message.map { "Playback stopped: \($0)" } ??
                        "Playback stopped during seeking (mpv reason \(reason))"
                    self.repeatTimer?.invalidate()
                    self.repeatTimer = nil
                    self.lockedSeekDirection = 0
                    self.targetSeconds = nil
                    self.stopShowingThumbnail()
                    self.playing = false
                    self.showPanel()
                } else if self.currentSeconds < 2 {
                    self.statusLabel.text = "The stream ended or could not load"
                    self.showPanel()
                } else if reason == 0 {
                    // A successful EOF always returns to the library, while
                    // marking the item watched even with rounded time-pos.
                    self.leavePlayback(naturalEnd: true)
                }
            default: break
            }
        }
    }

    private func buildUI() {
        remote.translatesAutoresizingMaskIntoConstraints = false
        remote.backgroundColor = .clear
        remote.receiver = self
        view.addSubview(remote)

        // Covers the actual video only while taking previews through mpv.
        // The unchanged movie frame stays visible behind the scrub UI.
        frozenVideo.frame = view.bounds
        frozenVideo.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        frozenVideo.contentMode = .scaleAspectFit
        frozenVideo.backgroundColor = .black
        frozenVideo.isUserInteractionEnabled = false
        frozenVideo.isHidden = true
        view.insertSubview(frozenVideo, aboveSubview: remote)

        idleLabel.translatesAutoresizingMaskIntoConstraints = false
        idleLabel.text = "NUVIO PLAYER\n\nChoose a stream in Nuvio"
        idleLabel.font = .systemFont(ofSize: 30, weight: .medium)
        idleLabel.textAlignment = .center
        idleLabel.numberOfLines = 0
        idleLabel.textColor = .white
        view.addSubview(idleLabel)

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.text = "Choose a stream in Nuvio"
        statusLabel.textColor = .white.withAlphaComponent(0.88)
        statusLabel.font = .systemFont(ofSize: 17)
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 2
        view.addSubview(statusLabel)

        // A transparent, one-line timeline replaces the large black transport box.
        panel.translatesAutoresizingMaskIntoConstraints = false
        panel.backgroundColor = .clear
        panel.isUserInteractionEnabled = false
        view.addSubview(panel)
        progress.translatesAutoresizingMaskIntoConstraints = false
        currentLabel.translatesAutoresizingMaskIntoConstraints = false
        endLabel.translatesAutoresizingMaskIntoConstraints = false
        currentLabel.textColor = .white
        endLabel.textColor = .white
        currentLabel.text = "0:00"
        endLabel.text = "--:--"
        currentLabel.font = .monospacedDigitSystemFont(ofSize: 21, weight: .medium)
        endLabel.font = .monospacedDigitSystemFont(ofSize: 21, weight: .medium)
        currentLabel.textAlignment = .left
        endLabel.textAlignment = .right
        panel.addSubview(currentLabel)
        panel.addSubview(endLabel)
        // Blue = played portion, white = actual saved thumbnail frames.
        // Steel Blue (#4682B4) for the played portion of the timeline.
        progress.progressTintColor = UIColor(red: 70.0 / 255.0, green: 130.0 / 255.0,
                                             blue: 180.0 / 255.0, alpha: 1)
        progress.trackTintColor = UIColor.white.withAlphaComponent(0.25)
        progress.layer.cornerRadius = 2
        progress.clipsToBounds = true
        panel.addSubview(progress)
        cachedTimeline.translatesAutoresizingMaskIntoConstraints = false
        cachedTimeline.layer.cornerRadius = 2
        cachedTimeline.clipsToBounds = true
        panel.addSubview(cachedTimeline)
        playbackPositionMarker.translatesAutoresizingMaskIntoConstraints = false
        playbackPositionMarker.backgroundColor = UIColor.white
        playbackPositionMarker.layer.cornerRadius = 3
        playbackPositionMarker.isUserInteractionEnabled = false
        // Draw over the progress fill and white cached sections so the
        // current playhead remains discernible even on a fully cached bar.
        panel.addSubview(playbackPositionMarker)
        cacheRateLabel.translatesAutoresizingMaskIntoConstraints = false
        cacheRateLabel.text = "VIDEO — Mb/s  ·  DISK — MB/s"
        cacheRateLabel.textColor = UIColor.white.withAlphaComponent(0.88)
        cacheRateLabel.font = .monospacedDigitSystemFont(
            ofSize: 15, weight: .medium)
        cacheRateLabel.textAlignment = .right
        cacheRateLabel.isUserInteractionEnabled = false
        // Always visible at the lower right during playback, not only when
        // the pause/seek panel is shown. No debug counters are displayed.
        cacheRateLabel.isHidden = true
        view.addSubview(cacheRateLabel)

        toolbar.translatesAutoresizingMaskIntoConstraints = false
        toolbar.axis = .horizontal
        toolbar.alignment = .center
        toolbar.spacing = 11
        toolbar.distribution = .fill
        // Text-based controls are intentionally used rather than SF Symbols:
        // the assetless sideloaded tvOS app returned nil for some of the
        // requested system icons, leaving three invisible buttons.
        // Circles use genuine Liquid Glass; each symbol is drawn with a
        // vector path so tvOS cannot silently omit the icon.
        for (name, kind) in [
            ("Audio", PlayerToolGlyph.Kind.waveform),
            ("Subtitles", .subtitles),
            ("Info", .info)
        ] {
            let circle = UIView()
            circle.translatesAutoresizingMaskIntoConstraints = false
            circle.layer.cornerRadius = 16.5
            // Glass highlights extend to the edge; don't mask the rim.
            circle.clipsToBounds = false
            circle.isUserInteractionEnabled = false
            addGlassBackdrop(to: circle, radius: 16.5)
            let glyph = PlayerToolGlyph(kind: kind)
            glyph.translatesAutoresizingMaskIntoConstraints = false
            glyph.accessibilityLabel = name
            circle.addSubview(glyph)
            NSLayoutConstraint.activate([
                glyph.centerXAnchor.constraint(equalTo: circle.centerXAnchor),
                glyph.centerYAnchor.constraint(equalTo: circle.centerYAnchor),
                glyph.widthAnchor.constraint(equalToConstant: 22.5),
                glyph.heightAnchor.constraint(equalToConstant: 22.5),
                circle.widthAnchor.constraint(equalToConstant: 33),
                circle.heightAnchor.constraint(equalToConstant: 33)
            ])
            toolbarButtons.append(glyph)
            toolbar.addArrangedSubview(circle)
        }
        panel.addSubview(toolbar)

        filmStrip.translatesAutoresizingMaskIntoConstraints = false
        // Infuse-style SINGLE thumbnail above the scrub bar, not a
        // five-picture strip. Keep the previous decoded frame while seeking.
        filmStrip.axis = .horizontal
        filmStrip.spacing = 0
        filmStrip.distribution = .fill
        filmStrip.alignment = .fill
        filmStrip.isUserInteractionEnabled = false
        filmStrip.clipsToBounds = true
        view.addSubview(filmStrip)
        let preview = UIImageView()
        preview.contentMode = .scaleAspectFill
        // Floating, independently decoded seek thumbnail, 20% larger
        // than the original 360 × 204 pt preview. Never cover the movie.
        // Aspect fill crops to the preview window; the FFmpeg decoder
        // also trims source-encoded black letterboxing.
        preview.backgroundColor = .black
        preview.layer.cornerRadius = 16
        // Clean edge: no white stroke around the floating thumbnail.
        preview.layer.borderWidth = 0
        preview.clipsToBounds = true
        preview.translatesAutoresizingMaskIntoConstraints = false
        frameViews.append(preview)
        filmStrip.addArrangedSubview(preview)

        previewLoadingLabel.translatesAutoresizingMaskIntoConstraints = false
        previewLoadingLabel.text = ""
        previewLoadingLabel.font = .systemFont(ofSize: 18, weight: .medium)
        previewLoadingLabel.textColor = .white.withAlphaComponent(0.78)
        previewLoadingLabel.textAlignment = .center
        previewLoadingLabel.isHidden = true
        preview.addSubview(previewLoadingLabel)
        NSLayoutConstraint.activate([
            previewLoadingLabel.leadingAnchor.constraint(equalTo: preview.leadingAnchor, constant: 6),
            previewLoadingLabel.trailingAnchor.constraint(equalTo: preview.trailingAnchor, constant: -6),
            previewLoadingLabel.centerYAnchor.constraint(equalTo: preview.centerYAnchor)
        ])
        filmStrip.alpha = 0
        // Use translucent glyphs with a faint glass-like highlight.
        // The row stays clear, without a capsule, blur panel or outline.
        seekTimeRow.translatesAutoresizingMaskIntoConstraints = false
        seekTimeRow.axis = .horizontal
        seekTimeRow.alignment = .center
        seekTimeRow.spacing = 2
        seekTimeRow.distribution = .fill
        seekTimeRow.backgroundColor = .clear
        seekTimeRow.isUserInteractionEnabled = false
        seekTimeRow.alpha = 0
        view.addSubview(seekTimeRow)

        seekTimeLabel.translatesAutoresizingMaskIntoConstraints = false
        seekTimeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        seekTimeLabel.textColor = UIColor.white.withAlphaComponent(0.50)
        seekTimeLabel.textAlignment = .right
        seekTimeLabel.backgroundColor = .clear
        seekTimeLabel.isUserInteractionEnabled = false
        seekTimeLabel.layer.shadowColor = UIColor.black.cgColor
        seekTimeLabel.layer.shadowOpacity = 0.22
        seekTimeLabel.layer.shadowRadius = 1.5
        seekTimeLabel.layer.shadowOffset = CGSize(width: 0, height: 1)
        seekTimeLabel.setContentCompressionResistancePriority(
            .required, for: .horizontal)
        seekTimeRow.addArrangedSubview(seekTimeLabel)

        // ~8pt visible diameter, keeping the existing uncached-only logic.
        seekPreviewSpinner.translatesAutoresizingMaskIntoConstraints = false
        seekPreviewSpinner.color = UIColor.white.withAlphaComponent(0.50)
        seekPreviewSpinner.transform = CGAffineTransform(scaleX: 0.42, y: 0.42)
        seekPreviewSpinner.hidesWhenStopped = true
        seekPreviewSpinner.stopAnimating()
        seekPreviewSpinner.isUserInteractionEnabled = false
        seekPreviewSpinner.accessibilityLabel = "Loading seek thumbnail"
        seekTimeRow.addArrangedSubview(seekPreviewSpinner)
        // Retain the proven picture-controls panel.
        picturePanel.translatesAutoresizingMaskIntoConstraints = false
        picturePanel.backgroundColor = .clear
        picturePanel.layer.cornerRadius = 18
        picturePanel.isHidden = true
        picturePanel.isUserInteractionEnabled = false
        view.addSubview(picturePanel)
        addGlassBackdrop(to: picturePanel, radius: 18)
        for label in [zoomLabel, stretchLabel, horizontalStretchLabel, saturationLabel, contrastLabel, brightnessLabel, hdrBoostLabel, vividLabel, dolbyVisionLabel, clarityLabel] {
            label.translatesAutoresizingMaskIntoConstraints = false
            label.font = .monospacedDigitSystemFont(ofSize: 23, weight: .semibold)
            label.textColor = .white
            picturePanel.addSubview(label)
        }
        colorStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        colorStatusLabel.font = .systemFont(ofSize: 17, weight: .medium)
        colorStatusLabel.textColor = .white.withAlphaComponent(0.75)
        colorStatusLabel.numberOfLines = 2
        picturePanel.addSubview(colorStatusLabel)
        updatePictureLabels()

        // Audio/subtitle/info menu shares the zoom panel's simple vertical layout.
        trackPanel.translatesAutoresizingMaskIntoConstraints = false
        trackPanel.backgroundColor = .clear
        trackPanel.layer.cornerRadius = 18
        trackPanel.isUserInteractionEnabled = false
        trackPanel.isHidden = true
        view.addSubview(trackPanel)
        addGlassBackdrop(to: trackPanel, radius: 18)
        let rows = UIStackView()
        rows.translatesAutoresizingMaskIntoConstraints = false
        rows.axis = .vertical
        rows.spacing = 9
        trackPanel.addSubview(rows)
        trackTitle.font = .systemFont(ofSize: 23, weight: .semibold)
        trackTitle.textColor = .white
        rows.addArrangedSubview(trackTitle)
        trackTitle.heightAnchor.constraint(equalToConstant: 40).isActive = true
        for _ in 0..<8 {
            let row = UIView()
            row.layer.cornerRadius = 9
            row.clipsToBounds = true
            let label = UILabel()
            label.translatesAutoresizingMaskIntoConstraints = false
            label.font = .systemFont(ofSize: 21, weight: .medium)
            label.textColor = .white
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.7
            let value = UILabel()
            value.translatesAutoresizingMaskIntoConstraints = false
            value.font = .monospacedDigitSystemFont(ofSize: 19, weight: .regular)
            value.textAlignment = .right
            value.textColor = .lightGray
            value.adjustsFontSizeToFitWidth = true
            value.minimumScaleFactor = 0.65
            value.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addSubview(label)
            row.addSubview(value)
            let height = row.heightAnchor.constraint(equalToConstant: 42)
            height.priority = .defaultHigh
            NSLayoutConstraint.activate([
                height,
                label.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 12),
                label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                label.trailingAnchor.constraint(lessThanOrEqualTo: value.leadingAnchor, constant: -12),
                value.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
                value.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                value.widthAnchor.constraint(lessThanOrEqualTo: row.widthAnchor, multiplier: 0.52)
            ])
            trackLabels.append(label)
            trackValueLabels.append(value)
            trackRowViews.append(row)
            rows.addArrangedSubview(row)
        }
        trackFooter.font = .systemFont(ofSize: 17, weight: .medium)
        trackFooter.textColor = UIColor.white.withAlphaComponent(0.75)
        trackFooter.numberOfLines = 3
        trackFooter.isHidden = true
        rows.addArrangedSubview(trackFooter)
        let movableThumbnailX = filmStrip.centerXAnchor.constraint(
            equalTo: view.leadingAnchor, constant: view.bounds.midX)
        thumbnailCenterXConstraint = movableThumbnailX

        let movablePlayheadX = playbackPositionMarker.centerXAnchor.constraint(
            equalTo: progress.leadingAnchor)
        playbackMarkerXConstraint = movablePlayheadX
        NSLayoutConstraint.activate([
            remote.topAnchor.constraint(equalTo: view.topAnchor),
            remote.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            remote.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            remote.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            idleLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            idleLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            idleLabel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.85),
            statusLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusLabel.bottomAnchor.constraint(equalTo: panel.topAnchor, constant: -20),
            statusLabel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.85),
            panel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            panel.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
            // Bring the entire bottom transport row close to the screen edge.
            // Unlike the floating seek thumbnail, only this control container
            // moves; its internal arrangement and seek behavior stay unchanged.
            panel.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            panel.heightAnchor.constraint(equalToConstant: 54),
            currentLabel.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 4),
            currentLabel.centerYAnchor.constraint(equalTo: panel.centerYAnchor),
            currentLabel.widthAnchor.constraint(equalToConstant: 105),
            progress.leadingAnchor.constraint(equalTo: currentLabel.trailingAnchor, constant: 12),
            progress.trailingAnchor.constraint(equalTo: endLabel.leadingAnchor, constant: -12),
            progress.centerYAnchor.constraint(equalTo: panel.centerYAnchor),
            progress.heightAnchor.constraint(equalToConstant: 5),
            cachedTimeline.leadingAnchor.constraint(equalTo: progress.leadingAnchor),
            cachedTimeline.trailingAnchor.constraint(equalTo: progress.trailingAnchor),
            cachedTimeline.centerYAnchor.constraint(equalTo: progress.centerYAnchor),
            cachedTimeline.heightAnchor.constraint(equalTo: progress.heightAnchor),
            // A 6 x 17-point white pill extends 6 points above and below
            // the 5-point timeline without becoming a tall divider.
            playbackPositionMarker.centerYAnchor.constraint(equalTo: progress.centerYAnchor),
            playbackPositionMarker.widthAnchor.constraint(equalToConstant: 6),
            playbackPositionMarker.heightAnchor.constraint(equalToConstant: 17),
            movablePlayheadX,
            cacheRateLabel.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
            cacheRateLabel.bottomAnchor.constraint(equalTo: panel.topAnchor, constant: -6),
            cacheRateLabel.widthAnchor.constraint(equalToConstant: 485),
            cacheRateLabel.heightAnchor.constraint(equalToConstant: 20),
            endLabel.trailingAnchor.constraint(equalTo: toolbar.leadingAnchor, constant: -17),
            endLabel.centerYAnchor.constraint(equalTo: panel.centerYAnchor),
            endLabel.widthAnchor.constraint(equalToConstant: 105),
            toolbar.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            toolbar.centerYAnchor.constraint(equalTo: panel.centerYAnchor),
            // Use the tested 733 × 360 floating preview size from the latest IPA.
            // Keep the preview above the timeline rather than full-screen.
            filmStrip.widthAnchor.constraint(equalToConstant: seekPreviewWidth),
            filmStrip.heightAnchor.constraint(equalToConstant: 360),
            movableThumbnailX,
            // Keep the most recent preview placement: 62% down from top.
            NSLayoutConstraint(item: filmStrip, attribute: .bottom,
                relatedBy: .equal, toItem: view, attribute: .bottom,
                multiplier: 0.62, constant: 0),
            // Just OUTSIDE the thumbnail, tucked below its bottom-right
            // edge. Keep the row in the root view (not the clipped preview).
            seekTimeRow.trailingAnchor.constraint(
                equalTo: filmStrip.trailingAnchor, constant: -8),
            seekTimeRow.topAnchor.constraint(
                equalTo: filmStrip.bottomAnchor, constant: 5),
            seekTimeRow.leadingAnchor.constraint(
                greaterThanOrEqualTo: filmStrip.leadingAnchor, constant: 8),
            picturePanel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 60),
            picturePanel.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -45),
            picturePanel.widthAnchor.constraint(equalToConstant: 565),
            // The top row is now the Dolby Vision output toggle.
            dolbyVisionLabel.topAnchor.constraint(equalTo: picturePanel.topAnchor, constant: 23),
            dolbyVisionLabel.leadingAnchor.constraint(equalTo: picturePanel.leadingAnchor, constant: 22),
            dolbyVisionLabel.trailingAnchor.constraint(equalTo: picturePanel.trailingAnchor, constant: -22),
            zoomLabel.topAnchor.constraint(equalTo: dolbyVisionLabel.bottomAnchor, constant: 10),
            zoomLabel.leadingAnchor.constraint(equalTo: dolbyVisionLabel.leadingAnchor),
            zoomLabel.trailingAnchor.constraint(equalTo: dolbyVisionLabel.trailingAnchor),
            stretchLabel.topAnchor.constraint(equalTo: zoomLabel.bottomAnchor, constant: 10),
            stretchLabel.leadingAnchor.constraint(equalTo: zoomLabel.leadingAnchor),
            stretchLabel.trailingAnchor.constraint(equalTo: zoomLabel.trailingAnchor),
            horizontalStretchLabel.topAnchor.constraint(equalTo: stretchLabel.bottomAnchor, constant: 10),
            horizontalStretchLabel.leadingAnchor.constraint(equalTo: zoomLabel.leadingAnchor),
            horizontalStretchLabel.trailingAnchor.constraint(equalTo: zoomLabel.trailingAnchor),
            saturationLabel.topAnchor.constraint(equalTo: horizontalStretchLabel.bottomAnchor, constant: 10),
            saturationLabel.leadingAnchor.constraint(equalTo: zoomLabel.leadingAnchor),
            saturationLabel.trailingAnchor.constraint(equalTo: zoomLabel.trailingAnchor),
            contrastLabel.topAnchor.constraint(equalTo: saturationLabel.bottomAnchor, constant: 10),
            contrastLabel.leadingAnchor.constraint(equalTo: zoomLabel.leadingAnchor),
            contrastLabel.trailingAnchor.constraint(equalTo: zoomLabel.trailingAnchor),
            brightnessLabel.topAnchor.constraint(equalTo: contrastLabel.bottomAnchor, constant: 10),
            brightnessLabel.leadingAnchor.constraint(equalTo: zoomLabel.leadingAnchor),
            brightnessLabel.trailingAnchor.constraint(equalTo: zoomLabel.trailingAnchor),
            hdrBoostLabel.topAnchor.constraint(equalTo: brightnessLabel.bottomAnchor, constant: 10),
            hdrBoostLabel.leadingAnchor.constraint(equalTo: zoomLabel.leadingAnchor),
            hdrBoostLabel.trailingAnchor.constraint(equalTo: zoomLabel.trailingAnchor),
            vividLabel.topAnchor.constraint(equalTo: hdrBoostLabel.bottomAnchor, constant: 10),
            vividLabel.leadingAnchor.constraint(equalTo: zoomLabel.leadingAnchor),
            vividLabel.trailingAnchor.constraint(equalTo: zoomLabel.trailingAnchor),
            clarityLabel.topAnchor.constraint(equalTo: vividLabel.bottomAnchor, constant: 10),
            clarityLabel.leadingAnchor.constraint(equalTo: zoomLabel.leadingAnchor),
            clarityLabel.trailingAnchor.constraint(equalTo: zoomLabel.trailingAnchor),
            colorStatusLabel.topAnchor.constraint(equalTo: clarityLabel.bottomAnchor, constant: 10),
            colorStatusLabel.leadingAnchor.constraint(equalTo: zoomLabel.leadingAnchor),
            colorStatusLabel.trailingAnchor.constraint(equalTo: zoomLabel.trailingAnchor),
            colorStatusLabel.bottomAnchor.constraint(equalTo: picturePanel.bottomAnchor, constant: -20),
            trackPanel.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -35),
            trackPanel.bottomAnchor.constraint(equalTo: panel.topAnchor, constant: -22),
            trackPanel.widthAnchor.constraint(equalToConstant: 650),
            rows.leadingAnchor.constraint(equalTo: trackPanel.leadingAnchor, constant: 23),
            rows.trailingAnchor.constraint(equalTo: trackPanel.trailingAnchor, constant: -23),
            rows.topAnchor.constraint(equalTo: trackPanel.topAnchor, constant: 20),
            rows.bottomAnchor.constraint(equalTo: trackPanel.bottomAnchor, constant: -20)
        ])
        // The floating preview remains beneath the progress/time labels,
        // tools and picture menus. It's non-interactive, so the Siri Remote
        // surface beneath it continues to receive presses and gestures.
        view.bringSubviewToFront(panel)
        view.bringSubviewToFront(cacheRateLabel)
        view.bringSubviewToFront(seekTimeRow)
        view.bringSubviewToFront(picturePanel)
        view.bringSubviewToFront(trackPanel)
        view.bringSubviewToFront(statusLabel)
        panel.isHidden = true
        updateToolbarFocus()
    }

    private func addGlassBackdrop(to target: UIView, radius: CGFloat) {
        let effect: UIVisualEffect
        if #available(tvOS 26.0, *) {
            effect = UIGlassEffect(style: .regular)
        } else {
            effect = UIBlurEffect(style: .dark)
        }
        let background = UIVisualEffectView(effect: effect)
        background.translatesAutoresizingMaskIntoConstraints = false
        background.isUserInteractionEnabled = false
        background.layer.cornerRadius = radius
        background.clipsToBounds = false
        target.insertSubview(background, at: 0)
        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: target.leadingAnchor),
            background.trailingAnchor.constraint(equalTo: target.trailingAnchor),
            background.topAnchor.constraint(equalTo: target.topAnchor),
            background.bottomAnchor.constraint(equalTo: target.bottomAnchor)
        ])
    }

    private func updateToolbarFocus() {
        for (index, icon) in toolbarButtons.enumerated() {
            let selected = toolbarFocused && toolPanel == .none && index == toolbarIndex
            icon.superview?.layer.borderWidth = selected ? 2.4 : 0
            icon.superview?.layer.borderColor = UIColor.white.withAlphaComponent(0.95).cgColor
            icon.superview?.backgroundColor = selected
                ? UIColor.white.withAlphaComponent(0.17)
                : .clear
        }
    }

    private func updatePictureLabels() {
        zoomLabel.text = "\(selectedPictureControl == 1 ? "▶ " : "   ")Zoom: \(Int((zoom * 100).rounded()))%"
        stretchLabel.text = "\(selectedPictureControl == 2 ? "▶ " : "   ")Vertical stretch: \(Int((verticalStretch * 100).rounded()))%"
        horizontalStretchLabel.text = "\(selectedPictureControl == 3 ? "▶ " : "   ")Horizontal stretch: \(Int((horizontalStretch * 100).rounded()))%"
        clarityLabel.text = "\(selectedPictureControl == 9 ? "▶ " : "   ")Clarity: \(clarityAvailable ? clarity.title(width: Double(claritySourceSize?.width ?? 0), height: Double(claritySourceSize?.height ?? 0)) : "Unavailable")"
        saturationLabel.text = "\(selectedPictureControl == 4 ? "▶ " : "   ")Saturation: \(Int((colorSaturation * 100).rounded()))%"
        contrastLabel.text = "\(selectedPictureControl == 5 ? "▶ " : "   ")Contrast: \(Int((colorContrast * 100).rounded()))%"
        brightnessLabel.text = "\(selectedPictureControl == 6 ? "▶ " : "   ")Brightness: \(Int((colorBrightness * 100).rounded()))%"
        hdrBoostLabel.text = pictureFiltersBlockedByDolbyVision
            ? "   HDR boost: unavailable (DV protected)"
            : "\(selectedPictureControl == 7 ? "▶ " : "   ")HDR boost (test): \(experimentalHDRColorBoost ? "ON" : "OFF")"
        vividLabel.text = "\(selectedPictureControl == 8 ? "▶ " : "   ")Vivid: \(vividEnabled ? "ON" : "OFF")"
        dolbyVisionLabel.text = "\(selectedPictureControl == 0 ? "▶ " : "   ")Dolby Vision: \(requiresNativeDolbyVision ? (dolbyVisionOutputEnabled ? "ON" : "OFF") : "N/A")"
        zoomLabel.textColor = selectedPictureControl == 1 ? .white : .lightGray
        stretchLabel.textColor = selectedPictureControl == 2 ? .white : .lightGray
        horizontalStretchLabel.textColor = selectedPictureControl == 3 ? .white : .lightGray
        clarityLabel.textColor = clarityAvailable ? (selectedPictureControl == 9 ? .white : .lightGray) : .gray
        let available = sourceColorMetadataReady && !pictureFiltersBlockedByDolbyVision
            && (!sourceIsHDR || experimentalHDRColorBoost)
            && !colorFilterFailed
        saturationLabel.textColor = available
            ? (selectedPictureControl == 4 ? .white : .lightGray)
            : .gray
        contrastLabel.textColor = available
            ? (selectedPictureControl == 5 ? .white : .lightGray)
            : .gray
        brightnessLabel.textColor = available
            ? (selectedPictureControl == 6 ? .white : .lightGray)
            : .gray
        hdrBoostLabel.textColor = sourceColorMetadataReady && sourceIsHDR
            && !pictureFiltersBlockedByDolbyVision
            ? (selectedPictureControl == 7 ? .white : .lightGray) : .gray
        vividLabel.textColor = available
            ? (selectedPictureControl == 8 ? .white : .lightGray)
            : .gray
        dolbyVisionLabel.textColor = requiresNativeDolbyVision
            ? (selectedPictureControl == 0 ? .white : .lightGray) : .gray
        if selectedPictureControl == 9 && !clarityAvailable {
            colorStatusLabel.text = "Requires confirmed SDR and native frame tap.\nHDR and Dolby Vision protected."
        } else if selectedPictureControl == 9 {
            colorStatusLabel.text = clarity == .off
                ? "GPU grain reduction, detail and upscale.\nSelect to cycle; HDR/DV untouched."
                : NuvioPictureStatus() + "\nSelect to cycle · Off compares original."
        } else if pendingDolbyVisionOutputRestore {
            colorStatusLabel.text = "Restoring native Dolby Vision…\nRemoving color filters before switching output."
        } else if requiresNativeDolbyVision && dolbyVisionOutputEnabled {
            colorStatusLabel.text = "Native DV · \(core?.nativeDisplayRequestDescription ?? "Waiting for display")\n" + (originalDolbyVisionProfile == 7 ? "P7 → 8.1 · FEL not combined." : "Source metadata protected · no clarity filter.")
        } else if requiresNativeDolbyVision && originalDolbyVisionProfile == 5 {
            colorStatusLabel.text = "DV OFF • Profile 5 has no HDR10 base.\nNative decoder protected; colors may differ."
        } else if !sourceColorMetadataReady {
            colorStatusLabel.text = "Checking source color format…"
        } else if colorFilterInFlight {
            colorStatusLabel.text = "Configuring color processing…"
        } else if colorFilterFailed {
            colorStatusLabel.text = "Video filter failed or HDR mode changed.\nBoost disabled; reset to try again."
        } else if sourceIsHDR && !experimentalHDRColorBoost {
            colorStatusLabel.text = requiresNativeDolbyVision && !dolbyVisionOutputEnabled
                ? "DV OFF • HDR fallback requested.\nEnable experimental HDR boost for color controls."
                : "Native HDR protected.\nTurn boost ON to test color changes."
        } else if sourceIsHDR {
            colorStatusLabel.text = "EXPERIMENTAL HDR: verify TV still shows HDR.\n\(vividEnabled ? "Vivid ON" : "Vivid OFF") • \(colorFilterVerified ? "Filter loaded" : "Verify picture changes")"
        } else if vividEnabled {
            colorStatusLabel.text = "Vivid (mpvRx 1.2 luma / 1.2 chroma)\n\(colorFilterVerified ? "Filter loaded" : "Applying…") • Select Vivid to turn off"
        } else {
            colorStatusLabel.text = colorEffectRequestedForVideo
                ? "SDR: \(colorFilterVerified ? "filter listed" : "testing processing")\n100% is original • Select resets all"
                : "SDR native picture • adjust or toggle Vivid\nSelect on Vivid row toggles • other rows reset"
        }
    }


    private func applyPictureTransform() {
        guard let layer = core?.sampleBufferDisplayLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DMakeScale(zoom * horizontalStretch, zoom * verticalStretch, 1)
        CATransaction.commit()
    }

    private func changePictureValue(_ direction: Int, stretchStepPercent: Int = 5) {
        switch selectedPictureControl {
        case 1:
            zoom = CGFloat(NuvioGeometry.adjusted(Double(zoom), direction: direction, step: stretchStepPercent, limits: 100...250))
            applyPictureTransform()
        case 2:
            // Clicks keep 5% steps; touchpad swipes adjust by exactly 1%.
            verticalStretch = CGFloat(NuvioGeometry.adjusted(Double(verticalStretch), direction: direction, step: stretchStepPercent, limits: 50...200))
            UserDefaults.standard.set(Int((verticalStretch * 100).rounded()), forKey: savedVerticalStretchKey)
            applyPictureTransform()
        case 3:
            horizontalStretch = CGFloat(NuvioGeometry.adjusted(Double(horizontalStretch), direction: direction, step: stretchStepPercent, limits: 50...200))
            UserDefaults.standard.set(Int((horizontalStretch * 100).rounded()), forKey: savedHorizontalStretchKey)
            applyPictureTransform()
        case 4 where sourceColorMetadataReady && !pictureFiltersBlockedByDolbyVision
            && (!sourceIsHDR || experimentalHDRColorBoost) && !colorFilterFailed:
            colorSaturation = min(1.50, max(0.60,
                (colorSaturation * 100 + Double(direction) * 5).rounded() / 100))
            UserDefaults.standard.set(colorSaturation, forKey: "Nuvio.ColorSaturation")
            colorEffectRequestedForVideo = true
            scheduleColorFilterUpdate()
        case 5 where sourceColorMetadataReady && !pictureFiltersBlockedByDolbyVision
            && (!sourceIsHDR || experimentalHDRColorBoost) && !colorFilterFailed:
            colorContrast = min(1.40, max(0.70,
                (colorContrast * 100 + Double(direction) * 5).rounded() / 100))
            UserDefaults.standard.set(colorContrast, forKey: "Nuvio.ColorContrast")
            colorEffectRequestedForVideo = true
            scheduleColorFilterUpdate()
        case 6 where sourceColorMetadataReady && !pictureFiltersBlockedByDolbyVision
            && (!sourceIsHDR || experimentalHDRColorBoost) && !colorFilterFailed:
            // Fade the luma boost above the encoded-black threshold so the
            // movie brightens without lifting OLED-black letterbox bars.
            colorBrightness = min(1.50, max(0.70,
                (colorBrightness * 100 + Double(direction) * 5).rounded() / 100))
            UserDefaults.standard.set(colorBrightness, forKey: "Nuvio.ColorBrightness")
            colorEffectRequestedForVideo = true
            scheduleColorFilterUpdate()
        case 7 where sourceColorMetadataReady && sourceIsHDR && !pictureFiltersBlockedByDolbyVision:
            // Remains an explicit opt-in for HDR sources. DV output stays
            // protected; HDR fallback on compatible profile 7/8 is experimental
            // because software copy/filter may still affect performance.
            experimentalHDRColorBoost = direction > 0
            colorEffectRequestedForVideo = experimentalHDRColorBoost
            if experimentalHDRColorBoost {
                // Once HDR is explicitly opted in, use the saved Vivid choice.
                vividEnabled = NuvioVividPreferences.isEnabled()
                // Make the opt-in visibly useful at neutral: a conservative
                // boost that users can fine-tune with the rows above.
                if abs(colorSaturation - 1.0) < 0.001
                    && abs(colorContrast - 1.0) < 0.001 {
                    colorSaturation = 1.10
                    colorContrast = 1.05
                }
            } else {
                // Disabling HDR boost must also turn off HDR software Vivid.
                vividEnabled = false
                colorFilterFailed = false
            }
            scheduleColorFilterUpdate()
        case 8 where sourceColorMetadataReady && !pictureFiltersBlockedByDolbyVision
            && (!sourceIsHDR || experimentalHDRColorBoost) && !colorFilterFailed:
            // Right enables, left disables. Save across future playback.
            vividEnabled = direction > 0
            NuvioVividPreferences.setEnabled(vividEnabled)
            scheduleColorFilterUpdate()
        case 9 where clarityAvailable:
            let next = max(0, min(NuvioClarity.upscale.rawValue, clarity.rawValue + direction))
            clarity = NuvioClarity(rawValue: next) ?? .off
            applyClarityMode()
        case 0 where requiresNativeDolbyVision:
            setDolbyVisionOutputEnabled(direction > 0)
        default: break
        }
        updatePictureLabels()
        showPanel()
    }

    private func toggleVivid() {
        guard sourceColorMetadataReady, !pictureFiltersBlockedByDolbyVision,
              (!sourceIsHDR || experimentalHDRColorBoost), !colorFilterFailed else { return }
        vividEnabled.toggle()
        NuvioVividPreferences.setEnabled(vividEnabled)
        scheduleColorFilterUpdate()
        updatePictureLabels()
        showPanel()
    }

    private func toggleDolbyVisionOutput() {
        setDolbyVisionOutputEnabled(!dolbyVisionOutputEnabled)
    }

    private func finishDolbyVisionRestoreIfReady() {
        guard pendingDolbyVisionOutputRestore, dolbyVisionOutputEnabled,
              !colorFilterActive, !colorFilterInFlight, !colorCopyMode,
              let core else { return }
        pendingDolbyVisionOutputRestore = false
        core.setDolbyVisionOutputAllowed(true)
        updatePictureLabels()
        showPanel()
    }

    private func setDolbyVisionOutputEnabled(_ enabled: Bool) {
        guard requiresNativeDolbyVision, let core,
              enabled != dolbyVisionOutputEnabled else { return }
        dolbyVisionOutputEnabled = enabled
        if enabled {
            // Strip the software filter, then restore direct VideoToolbox
            // decoding BEFORE asking tvOS to output Dolby Vision again.
            pendingDolbyVisionOutputRestore = true
            experimentalHDRColorBoost = false
            colorEffectRequestedForVideo = false
            vividEnabled = false
            colorFilterFailed = false
            scheduleColorFilterUpdate()
            finishDolbyVisionRestoreIfReady()
        } else {
            pendingDolbyVisionOutputRestore = false
            core.setDolbyVisionOutputAllowed(false)
            // Never enable HDR software processing just from the DV toggle.
            // HDR Boost remains a conscious, per-video opt-in.
            scheduleColorFilterUpdate()
        }
        updatePictureLabels()
        showPanel()
    }

    private func applyClarityMode() {
        NuvioPictureSetMode(clarityAvailable ? Int32(clarity.rawValue) : 0)
    }

    private func resetPicture() {
        zoom = 1
        verticalStretch = 1
        horizontalStretch = 1
        clarity = .off
        NuvioPictureReset()
        UserDefaults.standard.set(100, forKey: savedVerticalStretchKey)
        UserDefaults.standard.set(100, forKey: savedHorizontalStretchKey)
        colorSaturation = 1.0
        colorContrast = 1.0
        colorBrightness = 1.0
        experimentalHDRColorBoost = false
        // Reset returns to the new Vivid-ON factory picture preset.
        vividEnabled = true
        NuvioVividPreferences.setEnabled(true)
        colorEffectRequestedForVideo = false
        colorFilterFailed = false
        UserDefaults.standard.set(1.0, forKey: "Nuvio.ColorSaturation")
        UserDefaults.standard.set(1.0, forKey: "Nuvio.ColorContrast")
        UserDefaults.standard.set(1.0, forKey: "Nuvio.ColorBrightness")
        applyPictureTransform()
        scheduleColorFilterUpdate()
        updatePictureLabels()
    }

    private func checkColorSourceMetadata() {
        // Some streams don't publish dimensions before their first
        // playback-restart notification. The user can open Picture later;
        // query the decoded stream's color metadata directly instead of
        // permanently refusing to initialize the controls.
        guard let playbackCore = core,
              (playbackCore.videoSize != nil || !waitingForFirstFrame) else { return }
        let generation = playbackGeneration
        playbackCore.getPropertyAsync("video-params/gamma") {
            [weak self, weak playbackCore] result in
            guard let self, let playbackCore,
                  self.playbackGeneration == generation,
                  self.core === playbackCore else { return }
            let gamma = (try? result.get())?.lowercased() ?? ""
            if !gamma.isEmpty && gamma != "auto" { self.clarityGamma = gamma }
            if self.claritySourceSize == nil, let size = playbackCore.videoSize,
               size.width >= 16, size.height >= 16 { self.claritySourceSize = size }
            // The VideoToolbox/AVDisplayManager path preserves source HDR
            // metadata. Do not insert SDR lavfi processing into DV/PQ/HLG.
            let dv = playbackCore.doviProfile > 0
            let hdr = dv
                || playbackCore.lastSigPeak > 1.05
                || self.clarityGamma.contains("smpte2084")
                || self.clarityGamma.contains("pq")
                || self.clarityGamma.contains("hlg")
                || self.clarityGamma.contains("arib")
            if dv {
                self.originalIsDolbyVision = true
                if self.originalDolbyVisionProfile == 0 {
                    self.originalDolbyVisionProfile = playbackCore.doviProfile
                }
                if self.pictureFiltersBlockedByDolbyVision {
                    self.experimentalHDRColorBoost = false
                    self.colorEffectRequestedForVideo = false
                }
            }
            if self.sourceColorMetadataReady
                && self.sourceIsHDR == hdr
                && self.sourceIsDolbyVision == dv {
                if dv && self.pictureFiltersBlockedByDolbyVision {
                    self.scheduleColorFilterUpdate()
                }
                self.applyClarityMode()
                self.updatePictureLabels()
                return
            }
            // If an active experimental filter caused an apparent loss of
            // Dolby Vision, immediately disable and revert that filter.
            if self.sourceIsDolbyVision && !dv && self.experimentalHDRColorBoost
                && self.dolbyVisionOutputEnabled {
                self.experimentalHDRColorBoost = false
                self.colorFilterFailed = true
            }
            self.sourceColorMetadataReady = true
            self.sourceIsHDR = hdr
            self.sourceIsDolbyVision = dv
            self.applyClarityMode()
            self.updatePictureLabels()
            self.scheduleColorFilterUpdate()
        }
    }

    private func scheduleColorFilterUpdate() {
        colorFilterOperation += 1
        let operation = colorFilterOperation
        colorFilterTimer?.invalidate()
        colorFilterTimer = Timer.scheduledTimer(withTimeInterval: 0.23,
            repeats: false) { [weak self] _ in
            guard let self, self.colorFilterOperation == operation else { return }
            self.colorFilterTimer = nil
            self.applyColorFilterNow(operation: operation)
        }
    }

    private func applyColorFilterNow(operation: Int) {
        guard let playbackCore = core, operation == colorFilterOperation,
              sourceColorMetadataReady, !colorFilterInFlight else { return }
        let generation = playbackGeneration
        let nonneutral = abs(colorSaturation - 1.0) > 0.001
            || abs(colorContrast - 1.0) > 0.001
            || abs(colorBrightness - 1.0) > 0.001
        let colorEnabled = (vividEnabled || (nonneutral && colorEffectRequestedForVideo))
            && !pictureFiltersBlockedByDolbyVision
            && (!sourceIsHDR || experimentalHDRColorBoost)
            && !colorFilterFailed
        let enabled = colorEnabled
        // MPVKit's pinned FFmpeg supports lutyuv, but its old constant
        // brightness offset also brightened source-encoded black letterbox
        // and pillarbox pixels. Keep their original YUV black levels (SDR
        // and HDR) while fading the normal brightness/contrast changes into
        // the actual picture. This is a per-pixel black-matte detector, not
        // a rectangle overlay that could crop content or clash with zoom.
        // Native display bars are already pure black. Native DV output is
        // protected; compatible DV-to-HDR fallbacks require explicit HDR opt-in.
        let spec = NuvioBlackBarProtection.videoFilter(
            contrast: colorContrast, brightness: colorBrightness,
            saturation: colorSaturation, vivid: vividEnabled)
        let desiredSpec = enabled ? spec : ""
        if colorFilterActive && appliedVideoFilterSpec == desiredSpec {
            updatePictureLabels()
            return
        }

        // Never stack two filter graphs. Changes and disable requests remove
        // the existing graph before any other decoder configuration.
        if colorFilterActive {
            colorFilterInFlight = true
            func removed() {
                guard self.core === playbackCore, self.playbackGeneration == generation else { return }
                self.colorFilterInFlight = false
                self.colorFilterActive = false
                self.appliedVideoFilterSpec = ""
                self.colorFilterVerified = false
                self.scheduleColorFilterUpdate()
                self.updatePictureLabels()
            }
            playbackCore.commandAsync(["vf", "remove", "@nuvio-color"]) {
                [weak self, weak playbackCore] result in
                guard let self, let playbackCore, self.core === playbackCore,
                      self.playbackGeneration == generation else { return }
                if case .success = result { removed(); return }
                playbackCore.setPropertyAsync("vf", value: "") { result in
                    if case .success = result { removed(); return }
                    guard self.core === playbackCore, self.playbackGeneration == generation else { return }
                    self.colorFilterInFlight = false
                    self.colorFilterFailed = true

                    self.updatePictureLabels()
                }
            }
            return
        }

        // Restore original direct VideoToolbox as soon as effect is off.
        // This is important for native HDR/Dolby Vision metadata.
        if !enabled {
            guard colorCopyMode else {
                finishDolbyVisionRestoreIfReady()
                updatePictureLabels()
                return
            }
            colorFilterInFlight = true
            playbackCore.setPropertyAsync("hwdec", value: "videotoolbox") {
                [weak self, weak playbackCore] result in
                guard let self, let playbackCore, self.core === playbackCore,
                      self.playbackGeneration == generation else { return }
                self.colorFilterInFlight = false
                self.colorCopyMode = false
                if case .failure(let error) = result {
                    NSLog("[NuvioColor] Unable to restore direct decoder: %@",
                          error.localizedDescription)
                    self.colorFilterFailed = true
                }
                self.finishDolbyVisionRestoreIfReady()
                self.updatePictureLabels()
                if self.colorFilterOperation != operation {
                    self.scheduleColorFilterUpdate()
                }
            }
            return
        }

        // The enabled FFmpeg lutyuv graph cannot process opaque hardware video surfaces.
        // videotoolbox-copy supplies ordinary image frames to libavfilter.
        if !colorCopyMode {
            colorFilterInFlight = true
            colorFilterVerified = false
            updatePictureLabels()
            playbackCore.setPropertyAsync("hwdec", value: "videotoolbox-copy") {
                [weak self, weak playbackCore] result in
                guard let self, let playbackCore, self.core === playbackCore,
                      self.playbackGeneration == generation else { return }
                self.colorFilterInFlight = false
                switch result {
                case .success:
                    self.colorCopyMode = true
                    self.scheduleColorFilterUpdate()
                case .failure(let error):
                    self.colorFilterFailed = true
                    self.experimentalHDRColorBoost = false
                    NSLog("[NuvioColor] VideoToolbox copy mode rejected: %@",
                          error.localizedDescription)
                    self.scheduleColorFilterUpdate()
                }
                self.updatePictureLabels()
            }
            return
        }

        colorFilterInFlight = true
        colorFilterVerified = false
        updatePictureLabels()
        playbackCore.commandAsync(["vf", "add", spec]) {
            [weak self, weak playbackCore] result in
            guard let self, let playbackCore, self.core === playbackCore,
                  self.playbackGeneration == generation else { return }
            self.colorFilterInFlight = false
            if case .failure(let error) = result {
                self.colorFilterActive = false
                self.colorFilterFailed = true
                self.experimentalHDRColorBoost = false
                NSLog("[NuvioColor] FFmpeg video filter rejected: %@",
                      error.localizedDescription)
                self.scheduleColorFilterUpdate()
            } else {
                self.colorFilterActive = true
                self.appliedVideoFilterSpec = desiredSpec
                // Successful addition is not proof of active processing.
                // Inspect the named runtime filter list.
                playbackCore.getPropertyAsync("vf") { [weak self, weak playbackCore] property in
                    guard let self, let playbackCore,
                          self.core === playbackCore,
                          self.playbackGeneration == generation else { return }
                    let list = (try? property.get()) ?? ""
                    self.colorFilterVerified = list.contains("nuvio-color")
                    NSLog("[NuvioColor] vf graph %@; copy decoder requested",
                          self.colorFilterVerified ? "listed" : "unverified")
                    self.updatePictureLabels()
                    // Allow mpv time to reinitialize the decoder after the
                    // runtime hwdec switch. Querying immediately could read
                    // the outgoing decoder and mistakenly disable the effect.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                        [weak self, weak playbackCore] in
                        guard let self, let playbackCore,
                              self.core === playbackCore,
                              self.playbackGeneration == generation,
                              self.colorFilterActive, self.appliedVideoFilterSpec == desiredSpec,
                              (self.colorEffectRequestedForVideo || self.vividEnabled) else { return }
                        playbackCore.getPropertyAsync("hwdec-current") {
                            [weak self, weak playbackCore] decoderResult in
                            guard let self, let playbackCore,
                                  self.core === playbackCore,
                                  self.playbackGeneration == generation,
                                  self.colorFilterActive,
                                  self.appliedVideoFilterSpec == desiredSpec else { return }
                            let actual = (try? decoderResult.get()) ?? "unknown"
                            NSLog("[NuvioColor] actual hwdec after settle=%@", actual)
                            if actual == "videotoolbox" && !self.colorFilterVerified {
                                // A named graph reported active is stronger evidence than
                                // a transient hwdec-current value from decoder negotiation.
                                self.colorFilterFailed = true
                                self.experimentalHDRColorBoost = false
                                self.colorEffectRequestedForVideo = false
                                self.scheduleColorFilterUpdate()
                                self.updatePictureLabels()
                            }
                        }
                    }
                }
                if self.sourceIsHDR {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        [weak self, weak playbackCore] in
                        guard let self, let playbackCore,
                              self.core === playbackCore,
                              self.playbackGeneration == generation,
                              self.experimentalHDRColorBoost else { return }
                        playbackCore.getPropertyAsync("video-out-params/gamma") {
                            [weak self] gammaResult in
                            guard let self, self.core === playbackCore,
                                  self.playbackGeneration == generation,
                                  self.experimentalHDRColorBoost else { return }
                            let gamma = (try? gammaResult.get())?.lowercased() ?? ""
                            if ["bt.1886", "srgb", "gamma2"].contains(where: gamma.contains) {
                                self.experimentalHDRColorBoost = false
                                self.colorFilterFailed = true
                                self.updatePictureLabels()
                                self.scheduleColorFilterUpdate()
                                NSLog("[NuvioColor] Reverted boost on SDR output")
                            }
                        }
                    }
                }
            }
            self.updatePictureLabels()
            if self.colorFilterOperation != operation {
                self.scheduleColorFilterUpdate()
            }
        }
    }

    func remoteBegan(_ key: UIPress.PressType) {
        // User navigation explicitly reopens chrome after a committed seek.
        // The select that confirms a preview sets this back to true below.
        if key == .upArrow || key == .downArrow || key == .playPause {
            explicitChromeHidden = false
        }
        if key == .upArrow || key == .downArrow {
            // Lightweight diagnostics for correlating Siri Remote focus
            // changes with renderer capture. No signed media URL is logged.
            NSLog("[NuvioControls] %@ playback=%.1f renderer=%llu captures=%llu",
                  key == .upArrow ? "Up" : "Down", core?.timePos ?? 0,
                  NuvioFrameTapMatchedCount(), NuvioFrameTapCallbackCount())
        }
        // Keep the familiar "click Select to accept" behavior even if tvOS
        // briefly leaves focus on the transparent remote during a handoff.
        if key == .select, resumeButton.isFocused, !resumeButton.isHidden {
            acceptResume()
            return
        }
        if key == .select, skipIntroButton.isFocused, !skipIntroButton.isHidden {
            acceptSkipIntro()
            return
        }
        switch key {
        case .leftArrow, .rightArrow:
            let direction = key == .rightArrow ? 1 : -1
            if toolPanel == .picture {
                changePictureValue(direction)
            } else if toolPanel == .audio, trackChoices.indices.contains(choiceIndex),
                      trackChoices[choiceIndex].id.hasPrefix("setting-") {
                changeAudioSetting(trackChoices[choiceIndex].id, direction: direction)
            } else if toolPanel == .info {
                moveMediaInfoPage(direction)
            } else if toolPanel == .none {
                if targetSeconds != nil || previewIsVisible || lockedSeekDirection != 0 {
                    // Preview takes priority over toolbar focus. A short click
                    // steps its playhead; holding scrubs its preview without
                    // entering the separate locked FF/RW transport.
                    beginDirectionalSeek(direction)
                } else if toolbarFocused {
                    toolbarIndex = (toolbarIndex + direction + toolbarButtons.count) % toolbarButtons.count
                    updateToolbarFocus()
                    showPanel()
                } else if !isTouchScrubbing {
                    beginDirectionalSeek(direction)
                }
            }
        case .upArrow:
            if toolPanel == .picture {
                selectedPictureControl = max(0, selectedPictureControl - 1)
                updatePictureLabels()
                showPanel()
            } else if toolPanel == .info {
                scrollMediaInfo(-1)
            } else if toolPanel == .audio || toolPanel == .subtitles {
                choiceIndex = max(0, choiceIndex - 1)
                renderTrackPanel()
            } else if toolPanel == .none {
                // A preview is confirmed only by the center button.
                if previewIsVisible || targetSeconds != nil { showPanel(); return }
                toolbarFocused = false
                updateToolbarFocus()
                toolPanel = .picture
                picturePanel.isHidden = false
                selectedPictureControl = 0
                checkColorSourceMetadata()
                updatePictureLabels()
                showPanel()
            }
        case .downArrow:
            if toolPanel == .picture {
                selectedPictureControl = (selectedPictureControl + 1) % 10
                updatePictureLabels()
                showPanel()
            } else if toolPanel == .info {
                scrollMediaInfo(1)
            } else if toolPanel == .audio || toolPanel == .subtitles {
                choiceIndex = min(max(0, trackChoices.count - 1), choiceIndex + 1)
                renderTrackPanel()
            } else if toolPanel == .none {
                if previewIsVisible || targetSeconds != nil { showPanel(); return }
                toolbarFocused = true
                updateToolbarFocus()
                showPanel()
            }
        case .select:
            if toolPanel == .picture {
                if selectedPictureControl == 8 {
                    toggleVivid()
                } else if selectedPictureControl == 9 {
                    let ceiling = NuvioClarity.upscale.rawValue
                    changePictureValue(clarity.rawValue >= ceiling ? -ceiling : 1)
                } else if selectedPictureControl == 0 {
                    toggleDolbyVisionOutput()
                } else {
                    resetPicture()
                    showPanel()
                }
            } else if toolPanel == .audio || toolPanel == .subtitles {
                chooseSelectedTrack()
            } else if toolPanel == .info {
                moveMediaInfoPage(1, wrap: true)
            } else if lockedSeekDirection != 0 {
                // Seek confirmation outranks toolbar focus on the same click.
                finishLockedSeek(commit: true, resumeWhenCommitted: true)
            } else if targetSeconds != nil {
                resumeAfterLockedSeek = false
                // A single center click accepts the thumbnail and starts playback.
                commitSeek(resumeAfter: true, closeChrome: true)
            } else if toolbarFocused {
                explicitChromeHidden = false
                openToolbarSelection()
            } else {
                explicitChromeHidden = false
                togglePlayback()
            }
        case .playPause:
            if speakerTestInProgress { stopSpeakerTest(resume: true); return }
            if toolPanel == .none {
                if lockedSeekDirection != 0 {
                    // In the locked seek menu, Play/Pause confirms the
                    // preview just like Select and resumes from that frame.
                    finishLockedSeek(commit: true, resumeWhenCommitted: true)
                } else if targetSeconds != nil {
                    // In paused touchpad/arrow thumbnail seeking, the
                    // playback button commits the highlighted time exactly
                    // once and resumes instead of merely dismissing preview.
                    resumeAfterLockedSeek = false
                    commitSeek(resumeAfter: true, closeChrome: true)
                } else if previewIsVisible {
                    // Don't resume at a stale position if a preview has not
                    // yet established a seek target.
                    showPanel()
                } else {
                    togglePlayback()
                }
            }
        case .menu:
            // Once the video has ended, Back should return to Nuvio's stream
            // picker rather than leaving the standalone player on its idle view.
            if link == nil {
                returnToNuvio()
            } else if toolPanel != .none {
                closeToolPanel()
            } else if lockedSeekDirection != 0 {
                finishLockedSeek(commit: false)
                hidePlaybackChrome()
            } else if targetSeconds != nil {
                cancelUncommittedScrub()
                hidePlaybackChrome()
            } else if !panel.isHidden || previewIsVisible || toolbarFocused {
                hidePlaybackChrome()
            } else {
                confirmExit()
            }
        default: break
        }
    }

    func remoteEnded(_ key: UIPress.PressType) {
        guard key == .leftArrow || key == .rightArrow else { return }
        let direction = key == .rightArrow ? 1 : -1
        guard heldDirection == direction else { return }
        let wasPreviewPress = previewArrowPress
        let wasPreviewHold = previewArrowHoldStarted
        stopPreviewArrowHold()
        heldDirection = 0
        holdActivationTimer?.invalidate()
        holdActivationTimer = nil
        // The original hold-to-lock transport is unchanged outside preview.
        // Releasing a preview hold merely stops its repeat timer. Releasing
        // a short preview click steps one frame position (no movie seek).
        if lockedSeekDirection == 0 {
            if wasPreviewPress {
                if !wasPreviewHold { stepSeek(direction, commitAfterIdle: false) }
            } else {
                silentSkip(direction)
            }
        }
    }

    private func stopPreviewArrowHold() {
        previewArrowRepeatTimer?.invalidate()
        previewArrowRepeatTimer = nil
        if previewArrowPress {
            holdActivationTimer?.invalidate()
            holdActivationTimer = nil
            heldDirection = 0
        }
        previewArrowPress = false
        previewArrowHoldStarted = false
    }

    private func advanceHeldThumbnail(_ direction: Int) {
        guard previewArrowPress, previewArrowHoldStarted,
              heldDirection == direction, lockedSeekDirection == 0,
              targetSeconds != nil, core != nil else {
            stopPreviewArrowHold()
            return
        }
        // Reuse the manual click's 15-second preview step. The repeated
        // UI updates never seek mpv; only Select commits to actual playback.
        stepSeek(direction, commitAfterIdle: false)
    }

    private func beginDirectionalSeek(_ direction: Int) {
        // HDMI/first-frame startup must complete before seeking. Otherwise
        // heavy preview decode competes with the initial display transition.
        guard core != nil, !waitingForFirstFrame, !displayNegotiationPending,
              !isPreparingPlayback, heldDirection == 0 else { return }
        // Assign on press-began even in a locked transport. UIKit may
        // resend began callbacks for a held button; don't accelerate
        // multiple times from one physical press.
        heldDirection = direction
        if lockedSeekDirection != 0 {
            if direction == lockedSeekDirection {
                lockedSpeedIndex = min(lockedSeekSpeeds.count - 1, lockedSpeedIndex + 1)
            } else {
                lockedSeekDirection = direction
                lockedSpeedIndex = 0
            }
            // In visible thumbnail seeking, the arrows visit the NEXT actual
            // white cache marker, even if some 12s slots have not been saved.
            // Hold acceleration itself is left untouched.
            if let mark = adjacentCachedWhiteMark(from: targetSeconds ?? currentSeconds,
                                                  direction: direction) {
                targetSeconds = mark
            }
            scheduleFrames()
            refreshLabels()
            showPanel()
            return
        }
        if targetSeconds != nil && previewIsVisible {
            // In the existing thumbnail menu, a hold repeats preview steps
            // ONLY while physically held. Never call engageLockedSeek here.
            previewArrowPress = true
            previewArrowHoldStarted = false
            holdActivationTimer?.invalidate()
            holdActivationTimer = Timer.scheduledTimer(
                withTimeInterval: 0.47, repeats: false) { [weak self] _ in
                guard let self, self.previewArrowPress,
                      self.heldDirection == direction,
                      self.targetSeconds != nil, self.lockedSeekDirection == 0 else { return }
                self.holdActivationTimer = nil
                self.previewArrowHoldStarted = true
                self.advanceHeldThumbnail(direction)
                self.previewArrowRepeatTimer?.invalidate()
                self.previewArrowRepeatTimer = Timer.scheduledTimer(
                    withTimeInterval: 0.20, repeats: true) { [weak self] _ in
                    self?.advanceHeldThumbnail(direction)
                }
            }
            return
        }
        // No preview open: preserve the original hold-to-lock feature.
        holdActivationTimer?.invalidate()
        holdActivationTimer = Timer.scheduledTimer(withTimeInterval: 0.47, repeats: false) {
            [weak self] _ in
            guard let self, self.heldDirection == direction, self.core != nil else { return }
            self.engageLockedSeek(direction)
        }
    }

    private func engageLockedSeek(_ direction: Int) {
        guard lockedSeekDirection == 0, heldDirection == direction,
              core != nil, !waitingForFirstFrame else { return }
        resumeAfterLockedSeek = playing
        if playing {
            // Hold the last real video frame. No native full-screen seeking
            // or second moving timeline while the preview window updates.
            core?.setProperty("pause", value: "yes")
            playing = false
        }
        lockedSeekDirection = direction
        lockedSpeedIndex = 0
        holdActivationTimer?.invalidate()
        holdActivationTimer = nil
        seekCommitTimer?.invalidate()
        seekCommitTimer = nil
        // The movie stays at its current playback position while the
        // independent preview playhead advances. One seek commits on Select.
        targetSeconds = committedSeekTarget ?? currentSeconds
        advanceLockedSeek(elapsed: 0.4)
        hideTimer?.invalidate()
        repeatTimer?.invalidate()
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) {
            [weak self] _ in self?.advanceLockedSeek(elapsed: 0.35)
        }
    }

    private func advanceLockedSeek(elapsed: Double) {
        guard lockedSeekDirection != 0 else { return }
        let direction = lockedSeekDirection
        let base = targetSeconds ?? currentSeconds
        let bound = totalSeconds > 0 ? totalSeconds : 86_400
        targetSeconds = max(0, min(bound,
            base + Double(direction) * elapsed * lockedSeekSpeeds[lockedSpeedIndex]))
        scheduleFrames()
        refreshLabels()
        showPanel()
    }

    private func finishLockedSeek(commit: Bool, resumeWhenCommitted: Bool? = nil) {
        repeatTimer?.invalidate()
        repeatTimer = nil
        holdActivationTimer?.invalidate()
        holdActivationTimer = nil
        heldDirection = 0
        lockedSeekDirection = 0
        lockedSpeedIndex = 0
        let restorePlayback = resumeAfterLockedSeek
        if commit {
            resumeAfterLockedSeek = false
            commitSeek(resumeAfter: resumeWhenCommitted ?? restorePlayback,
                       closeChrome: true)
        } else {
            // Canceling restores the original position; hide after cancelling.
            resumeAfterLockedSeek = restorePlayback
            cancelUncommittedScrub()
            showPanel()
        }
    }

    private func silentSkip(_ direction: Int) {
        guard let core, !waitingForFirstFrame, !displayNegotiationPending else { return }
        // Crucially: NO progress bar and NO thumbnails for a quick click
        // or swipe, whether the film is currently playing or paused.
        let base = committedSeekTarget ?? max(0, core.timePos, currentSeconds)
        let maxTime = totalSeconds > 0 ? totalSeconds : 86_400
        let dest = max(0, min(maxTime, base + 15.0 * Double(direction)))
        currentSeconds = dest
        committedSeekTarget = dest
        committedSeekDate = Date()
        invalidateSpatialWarmSeek()
        deferSpatialPreparationForSeek()
        holdSpatialForCommittedSeek(core, resume: false)
        // For a proven spatial session, exact video landing permits audio
        // preparation to overlap video seeking instead of following it.
        let seekMode = spatialPhase == .off ? "absolute" : "absolute+exact"
        warmSpatialSeek(at: dest)
        core.command(["seek", String(format: "%.3f", dest), seekMode])
        refreshLabels()
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // Geometry rows use precise 1% swipes; other controls remain click-only.
        if toolPanel == .picture {
            return (1...3).contains(selectedPictureControl) && gestureRecognizer is UISwipeGestureRecognizer
        }
        guard core != nil, toolPanel == .none, !toolbarFocused,
              !waitingForFirstFrame, !displayNegotiationPending,
              !isPreparingPlayback else { return false }
        // A pan can begin while playing as a circular-seek candidate.
        // A normal straight swipe still performs the regular silent skip.
        if gestureRecognizer is UIPanGestureRecognizer { return true }
        if gestureRecognizer is UISwipeGestureRecognizer {
            return lockedSeekDirection == 0 && !previewIsVisible
        }
        return true
    }

    @objc private func remoteSwipe(_ recognizer: UISwipeGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        let direction = recognizer.direction == .right ? 1 : -1
        if toolPanel == .picture {
            guard (1...3).contains(selectedPictureControl) else { return }
            changePictureValue(direction, stretchStepPercent: 1)
            return
        }
        guard core != nil, toolPanel == .none, !toolbarFocused,
              !waitingForFirstFrame, !displayNegotiationPending,
              lockedSeekDirection == 0, !isTouchScrubbing else { return }
        if playing {
            silentSkip(direction)
        } else {
            // Touchpad preview is sticky until Select, even after a flick.
            let base = targetSeconds ?? currentSeconds
            let bound = totalSeconds > 0 ? totalSeconds : 86_400
            targetSeconds = max(0, min(bound,
                base + Double(direction) * 15.0))
            scheduleFrames()
            refreshLabels()
            showPanel()
        }
    }

    @objc private func touchScrub(_ gesture: UIPanGestureRecognizer) {
        guard core != nil, toolPanel == .none, !toolbarFocused,
              !waitingForFirstFrame, !displayNegotiationPending,
              !isPreparingPlayback else { return }
        switch gesture.state {
        case .began:
            guard heldDirection == 0 else { return }
            seekCommitOperationID += 1
            isTouchScrubbing = true
            // A new pan cancels any outstanding remote preview decode.
            thumbTimer?.invalidate()
            thumbTimer = nil
            thumbs.cancel()
            currentPreviewSerial += 1
            lastPreviewRequestedBucket = nil
            lastCacheLookupBucket = nil
            lastLiveTouchpadRequest = .distantPast
            panLastTranslation = .zero
            panLastHeading = nil
            panTravelPoints = 0
            panTurnRadians = 0
            circularSeekActive = false
            seekCommitTimer?.invalidate()
            seekCommitTimer = nil

            if lockedSeekDirection != 0 {
                // Enter circular/linear touch browsing from a locked FF/RW
                // without losing its original resume-after-commit intent.
                repeatTimer?.invalidate()
                repeatTimer = nil
                lockedSeekDirection = 0
                lockedSpeedIndex = 0
            }
            panStartedWhilePlaying = playing && targetSeconds == nil
            if !panStartedWhilePlaying {
                touchpadPreviewMode = true
                panOriginSeconds = targetSeconds ?? currentSeconds
                targetSeconds = panOriginSeconds
                PlayerStartupDiagnostics.mark("touchpad-preview-active")
                scheduleFrames()
                refreshLabels()
                showPanel()
            }
        case .changed:
            guard isTouchScrubbing else { return }
            let translation = gesture.translation(in: remote)
            let deltaX = Double(translation.x - panLastTranslation.x)
            let deltaY = Double(translation.y - panLastTranslation.y)
            panLastTranslation = translation
            let length = hypot(deltaX, deltaY)
            if length >= 2.0 {
                let heading = atan2(deltaY, deltaX)
                if let previous = panLastHeading {
                    var turn = heading - previous
                    if turn > .pi { turn -= 2 * .pi }
                    if turn < -.pi { turn += 2 * .pi }
                    // Ignore implausible jumps produced by sparse UIKit
                    // touch updates instead of mistaking them for a circle.
                    if abs(turn) < 1.1 { panTurnRadians += turn }
                }
                panLastHeading = heading
                panTravelPoints += length
            }
            let bound = totalSeconds > 0 ? totalSeconds : 86_400
            if !circularSeekActive &&
                panTravelPoints > 34 && abs(panTurnRadians) > 0.85 {
                circularSeekActive = true
                if panStartedWhilePlaying {
                    // A straight swipe skips silently. Only after genuine
                    // curvature do we freeze video and enter thumbnail mode.
                    panStartedWhilePlaying = false
                    touchpadPreviewMode = true
                    resumeAfterLockedSeek = true
                    core?.setProperty("pause", value: "yes")
                    playing = false
                    targetSeconds = committedSeekTarget ?? currentSeconds
                    PlayerStartupDiagnostics.mark("touchpad-circular-preview")
                }
                circularSeekOrigin = targetSeconds ?? currentSeconds
                circularTurnOrigin = panTurnRadians
            }
            if circularSeekActive {
                // Fine control: a full rotation moves 24 seconds instead
                // of 90-600 seconds. Clockwise adds; counterclockwise subtracts.
                let turnSeconds = 24.0
                let revolutions = (panTurnRadians - circularTurnOrigin) / (2.0 * .pi)
                targetSeconds = max(0, min(bound,
                    circularSeekOrigin + revolutions * turnSeconds))
            } else if !panStartedWhilePlaying {
                // Preserve the existing, gentle straight-line scrubbing.
                let sensitivity = max(0.08, min(0.24, bound / 48_000.0))
                targetSeconds = max(0, min(bound,
                    panOriginSeconds + Double(translation.x) * sensitivity))
            }
            if !panStartedWhilePlaying {
                scheduleFrames()
                refreshLabels()
                showPanel()
            }
        case .ended:
            guard isTouchScrubbing else { return }
            isTouchScrubbing = false
            if panStartedWhilePlaying {
                // A normal straight flick keeps the previous 15-second
                // no-thumbnail seek behavior while the video is running.
                let translation = gesture.translation(in: remote)
                if abs(translation.x) >= 35 &&
                    abs(translation.x) > abs(translation.y) * 1.2 {
                    silentSkip(translation.x > 0 ? 1 : -1)
                }
                panStartedWhilePlaying = false
                return
            }
            // Release NEVER commits or dismisses a seek preview.
            // Trigger the latest selected frame rather than waiting for
            // a live-motion throttle timer after the finger lifts.
            thumbTimer?.invalidate()
            thumbTimer = nil
            scheduleFrames()
            refreshLabels()
            showPanel()
        case .cancelled, .failed:
            guard isTouchScrubbing else { return }
            isTouchScrubbing = false
            panStartedWhilePlaying = false
            // A cancelled gesture does not silently commit; Select remains
            // the only way to accept the indicated target.
            if targetSeconds != nil {
                scheduleFrames()
                showPanel()
            }
        default: break
        }
    }

    private func hidePlaybackChrome() {
        explicitChromeHidden = true
        hideTimer?.invalidate()
        toolbarFocused = false
        controlsVisible = false
        panel.isHidden = true
        cacheRateLabel.isHidden = true
        statusLabel.isHidden = true
        stopShowingThumbnail()
        updateToolbarFocus()
    }

    private func cancelUncommittedScrub() {
        stopPreviewArrowHold()
        seekCommitTimer?.invalidate()
        seekCommitTimer = nil
        targetSeconds = nil
        circularSeekActive = false
        panStartedWhilePlaying = false
        let shouldResume = resumeAfterLockedSeek
        resumeAfterLockedSeek = false
        let wasUsingMainDecoder = mainFramePreviewOrigin != nil
        stopShowingThumbnail(resumeAfterRestore: shouldResume)
        PlayerStartupDiagnostics.clear()
        if shouldResume && !wasUsingMainDecoder {
            if spatialHolding && spatialPhase != .off {
                spatialResumeAfterHold = true
            } else {
                core?.setProperty("pause", value: "no")
                playing = true
            }
        }
        refreshLabels()
    }

    private func stopShowingThumbnail(restoreMain: Bool = true,
                                      resumeAfterRestore: Bool = false) {
        stopPreviewArrowHold()
        mainFramePreviewGeneration += 1
        mainFramePreviewBusy = false
        mainFramePreviewAwaitingSeek = false
        mainFramePreviewPending = nil
        mainFramePreviewTarget = nil
        let origin = mainFramePreviewOrigin
        mainFramePreviewOrigin = nil
        if restoreMain, let origin, let playbackCore = core {
            mainFramePreviewRestoreTarget = origin
            mainFramePreviewResumeAfterRestore = resumeAfterRestore
            playbackCore.commandAsync(["seek",
                String(format: "%.3f", origin), "absolute"]) { [weak self] _ in
                // If the backend doesn't publish a playback-restart, never
                // trap the user behind a frozen frame indefinitely.
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                    guard let self,
                          self.mainFramePreviewRestoreTarget == origin else { return }
                    self.finishNativePreviewRestore()
                }
            }
        } else if !restoreMain {
            // Commit seeks retain the cover until the selected frame appears.
        } else {
            frozenVideo.isHidden = true
            frozenVideo.image = nil
        }
        touchpadPreviewMode = false
        thumbTimer?.invalidate()
        thumbTimer = nil
        previewHideTimer?.invalidate()
        previewHideTimer = nil
        previewIsVisible = false
        filmStrip.alpha = 0
        seekTimeRow.alpha = 0
        seekPreviewSpinner.stopAnimating()
        previewLoadingLabel.isHidden = true
        // Keep one previous image in memory across seek sessions for this
        // movie. New media still clears it in the open/start path.
        lastPreviewRequestedBucket = nil
        lastCacheLookupBucket = nil
        thumbs.cancel()
        currentPreviewSerial += 1
    }

    // Nuvio's registered URL scheme hands focus back to the originating app.
    private let returnToNuvioURL = URL(string: "nuvio://return")
    private var returningToNuvio = false

    private func returnToNuvio() {
        guard !returningToNuvio, let url = returnToNuvioURL else { return }
        returningToNuvio = true
        UIApplication.shared.open(url, options: [:]) { [weak self] opened in
            self?.returningToNuvio = false
            if !opened {
                self?.statusLabel.text = "Choose a stream in Nuvio"
            }
        }
    }

    private func confirmExit() {
        guard link != nil else { return }
        let alert = UIAlertController(title: "Stop watching?",
            message: "Exit the current video?", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Keep Watching", style: .cancel) { [weak self] _ in
            self?.showPanel()
        })
        alert.addAction(UIAlertAction(title: "Exit Video", style: .destructive) { [weak self] _ in
            self?.leavePlayback()
        })
        present(alert, animated: true)
    }

    private func closeToolPanel() {
        if toolPanel == .audio && audioPage != .main {
            backAudioPage()
            showPanel()
            return
        }
        trackRefreshID += 1
        toolPanel = .none
        picturePanel.isHidden = true
        trackPanel.isHidden = true
        toolbarFocused = true
        updateToolbarFocus()
        showPanel()
    }

    private func openToolbarSelection() {
        guard core != nil else { return }
        trackRefreshID += 1
        let request = trackRefreshID
        if toolbarIndex == 2 {
            toolPanel = .info
            infoPage = .file
            infoScrollOffset = 0
            infoLastPropertyPoll = 0
            infoLoadInFlight = false
            infoVideoRows = []
            infoValues = [:]
            infoVideoBitrate = "Not reported"
            infoLoadedMode = ""
            infoLastRefresh = 0
            infoRows = ["Reading file properties…"]
            renderTrackPanel()
            loadMediaInfo(request: request)
        } else {
            toolPanel = toolbarIndex == 0 ? .audio : .subtitles
            audioPage = .main
            audioTrackChoices = []
            trackChoices = toolPanel == .audio ? audioSettingsRows() : []
            choiceIndex = 0
            renderTrackPanel()
            loadTracks(request: request)
            if toolPanel == .audio { scheduleAudioMetadata() }
        }
        toolbarFocused = false
        updateToolbarFocus()
        showPanel()
    }

    private func renderTrackPanel() {
        picturePanel.isHidden = true
        trackPanel.isHidden = false
        trackFooter.isHidden = toolPanel != .audio && toolPanel != .info
        if toolPanel == .info {
            trackTitle.text = infoPage.title
            infoScrollOffset = max(0, min(infoScrollOffset, max(0, infoRows.count - trackLabels.count)))
            trackFooter.text = mediaInfoFooter
            for i in trackLabels.indices {
                let index = i + infoScrollOffset
                trackRowViews[i].isHidden = index >= infoRows.count
                trackRowViews[i].backgroundColor = .clear
                trackLabels[i].text = index < infoRows.count ? infoRows[index] : ""
                trackLabels[i].textColor = .white.withAlphaComponent(0.86)
                trackValueLabels[i].text = ""
            }
            return
        }
        if toolPanel == .audio {
            switch audioPage {
            case .main: trackTitle.text = "Audio"
            case .tracks: trackTitle.text = "Audio tracks"
            case .presets: trackTitle.text = "Sound preset"
            case .mix: trackTitle.text = "Sound adjustments"
            case .equalizer: trackTitle.text = "Equalizer"
            case .output: trackTitle.text = "Output & synchronization"
            case .diagnostics: trackTitle.text = "Audio diagnostics"
            case .speakerTest: trackTitle.text = "Speaker test"
            }
            var status = audioStatusText
            if audioPage == .mix, (NuvioAudioMix.channelMap(audioSourceLayout)?.channels.count ?? 0) < 3 {
                status += "\nChannel trims require multichannel PCM."
            } else if audioPage == .speakerTest {
                status += "\nLow-level PCM test only; not Atmos height channels."
            }
            trackFooter.text = status
        } else { trackTitle.text = "Subtitles" }
        let top = max(0, min(choiceIndex - 3, max(0, trackChoices.count - trackLabels.count)))
        for row in trackLabels.indices {
            let index = top + row
            let exists = index < trackChoices.count
            trackRowViews[row].isHidden = !exists && !(trackChoices.isEmpty && row == 0)
            if exists {
                let track = trackChoices[index]
                let focused = choiceIndex == index
                trackLabels[row].text = track.caption
                trackValueLabels[row].text = track.value ?? (track.selected ? "✓" : "")
                trackLabels[row].textColor = focused ? .white : UIColor.white.withAlphaComponent(0.85)
                trackValueLabels[row].textColor = focused ? .white : .lightGray
                trackRowViews[row].backgroundColor = focused ? UIColor.white.withAlphaComponent(0.15) : .clear
            } else {
                trackLabels[row].text = trackChoices.isEmpty && row == 0 ? "Reading tracks…" : ""
                trackValueLabels[row].text = ""
                trackRowViews[row].backgroundColor = .clear
            }
        }
    }

    private func chooseSelectedTrack() {
        guard let core, trackChoices.indices.contains(choiceIndex) else { return }
        let choice = trackChoices[choiceIndex]
        if toolPanel == .audio && choice.id.hasPrefix("setting-") {
            if choice.id == "setting-delay" {
                setAudioDelay(0)
            } else if choice.id != "setting-message" {
                changeAudioSetting(choice.id, direction: 1, selected: true)
            }
            return
        }
        if toolPanel == .subtitles && choice.id == "permanent-subtitle-toggle" {
            let disable = !permanentlyDisableSubtitles
            UserDefaults.standard.set(disable, forKey: persistentSubtitlesKey)
            // Applies immediately, and the saved preference survives every
            // stream change and future app launches.
            hasSelectedSubtitlesManually = disable
            core.setProperty("sid", value: "no")
            if !disable {
                if subtitleURLToLoad == nil {
                    scheduleForcedEnglishSubtitleSelection()
                } else {
                    core.setProperty("sid", value: "auto")
                }
            }
            closeToolPanel()
            return
        }
        let property = toolPanel == .audio ? "aid" : "sid"
        if toolPanel == .audio {
            hasSelectedPreferredAudio = true
            nativeDolbyFallbackTrackID = nil
            automaticSpatialAttempt = nil
            selectAudioTrack(choice.id)
            // Stay in the track page so the new checkmark and status are visible.
            return
        } else {
            hasSelectedSubtitlesManually = true
            core.setProperty(property, value: choice.id)
        }
        closeToolPanel()
    }

    private var effectiveAudioMix: NuvioAudioMix { audioPreset.mix(custom: customMix) }
    private var audioEffectsProtected: Bool { nativeDolbyRequested || spatialPhase != .off }
    private func setting(_ id: String, _ caption: String, _ value: String? = nil) -> TrackChoice {
        TrackChoice(id: "setting-" + id, caption: caption, selected: false, value: value)
    }
    private func db(_ value: Int) -> String { value > 0 ? "+\(value) dB" : "\(value) dB" }
    private func audioOutputValue(_ output: NuvioAudioOutput) -> String {
        if output == .adaptive {
            return NuvioImmersiveAudio.adaptiveLayout(maxChannels: AVAudioSession.sharedInstance().maximumOutputNumberOfChannels)
        }
        return output.mpvValue
    }
    private var audioStatusText: String {
        if spatialPhase == .preparing {
            return audioSettingsMessage.isEmpty ? "Preparing TrueHD spatial audio…" : audioSettingsMessage
        }
        if spatialPhase == .active {
            if !audioSettingsMessage.isEmpty { return audioSettingsMessage }
            return "TrueHD spatial audio · 7.1.4 APAC (lossy) · " + spatialOutputStatus + ". Verify the receiver format on your soundbar."
        }
        if audioSettingsBusy || audioTrackChangeBusy || audioMixBusy { return audioSettingsMessage.isEmpty ? "Applying audio settings…" : audioSettingsMessage }
        if !audioSettingsMessage.isEmpty {
            if !nativeDolbyRequested && !activeAudioFilter.isEmpty && !audioMixFailed {
                return audioSettingsMessage + (audioFilterVerified ? " · PCM effects active" : " · PCM filter accepted")
            }
            return audioSettingsMessage
        }
        if nativeDolbyRequested { return nativeDolbyVerified ? "Native DD+ active · Atmos depends on source and soundbar" : "Checking native Dolby output…" }
        if audioMixFailed { return "PCM effect unavailable · original audio retained" }
        if !activeAudioFilter.isEmpty { return audioFilterVerified ? "PCM effects active" : "PCM filter accepted · output not yet verified" }
        if audioPreset == .original { return "Original decoded PCM · no effects" }
        return "No applicable PCM effects for this source"
    }

    private func audioSettingsRows() -> [TrackChoice] {
        let mix = effectiveAudioMix
        let session = AVAudioSession.sharedInstance()
        switch audioPage {
        case .main:
            let codec = audioProperties["codec"] ?? audioProperties["codecName"] ?? ""
            return [
                setting("tracks", "Audio tracks", codec.isEmpty ? "Choose ›" : codec.uppercased() + " ›"),
                setting("preset", "Sound preset", (audioEffectsProtected ? "PCM bypassed" : audioPreset.title) + " ›"),
                setting("native", "Native Dolby (DD+)", nativeDolbyRequested ? (nativeDolbyVerified ? "On" : "Checking…") : "Off"),
                setting("spatial", "TrueHD Atmos (Beta)", spatialPhase == .off ? "Off" : (spatialPhase == .active ? "On" : "Preparing…")),
                setting("mix", "Sound adjustments", "›"),
                setting("outputpage", "Output & synchronization", "›"),
                setting("diagnostics", "Diagnostics & speaker test", "›")
            ]
        case .tracks:
            return [setting("back", "‹ Audio")] + (audioTrackChoices.isEmpty
                ? [setting("message", "Reading audio tracks…")] : audioTrackChoices)
        case .presets:
            return [setting("back", "‹ Audio")] + NuvioAudioPreset.allCases.map { preset in
                TrackChoice(id: "setting-preset-\(preset.rawValue)", caption: preset.title,
                    selected: audioPreset == preset, value: nil)
            }
        case .output:
            return [setting("back", "‹ Audio"),
                    setting("output", "PCM channel layout", audioOutput.title),
                    setting("quality", "Best English audio", audioAutoQuality ? "On" : "Off"),
                    setting("autospatial", "Auto TrueHD Atmos (Beta)", autoTrueHDAtmos ? "On" : "Off"),
                    setting("autonative", "Auto Native Dolby (DD+)", autoNativeDolby ? "On" : "Off"),
                    setting("delay", "Audio delay", "\(audioDelayMs) ms")]
        case .mix:
            return [setting("back", "‹ Audio"),
                    setting("center", "Center channel", db(mix.center)),
                    setting("surround", "Surround channels", db(mix.surround)),
                    setting("dialogue", "Dialogue enhancement", mix.presence ? "On" : "Off"),
                    setting("quiet", "Reduce loud sounds", mix.compression ? "On" : "Off"),
                    setting("leveling", "Volume leveling", mix.leveling ? "On" : "Off"),
                    setting("eq", "10-band equalizer", "›"),
                    setting("resetmix", "Reset custom mix")]
        case .equalizer:
            var rows = [setting("back", "‹ Sound adjustments"), setting("reseteq", "Reset equalizer")]
            for (index, frequency) in NuvioAudioMix.frequencies.enumerated() {
                let label = frequency >= 1000 ? "\(frequency / 1000) kHz" : "\(frequency) Hz"
                rows.append(setting("band-\(index)", label, db(mix.bands[index])))
            }
            return rows
        case .diagnostics:
            let route = session.currentRoute.outputs.map { $0.portName }.joined(separator: ", ")
            if spatialPhase != .off {
                let actual = mediaAudioLines(values: [:])
                var spatialRows = [
                    setting("back", "‹ Audio"),
                    setting("speakers", "Speaker test"),
                    setting("refreshdiagnostics", "Refresh measurements")
                ]
                spatialRows += actual.details.map { setting("message", $0) }
                spatialRows.append(setting("message", "Audio route", route.isEmpty ? "Not reported" : route))
                spatialRows.append(setting("message", "MPV decoder", spatialPCMDisabled ? "Video-only" : "Muted PCM"))
                if let failure = spatialLastFailure {
                    spatialRows.append(setting("message", "Last TrueHD fallback", failure))
                }
                return spatialRows
            }
            var rows = [
                setting("back", "‹ Audio"),
                setting("speakers", "Speaker test", "›"),
                setting("refreshdiagnostics", "Refresh measurements"),
                setting("message", "Source", (audioProperties["codec"] ?? audioProperties["codecName"] ?? "Unknown").uppercased()),
                setting("message", "Source layout", audioSourceLayout.isEmpty ? "Unknown" : audioSourceLayout),
                setting("message", "Source sample rate", (audioProperties["inputRate"] ?? "?") + " Hz"),
                setting("message", "Output driver", audioProperties["driver"] ?? "?"),
                setting("message", "Output format", audioProperties["outputFormat"] ?? "?"),
                setting("message", "Output layout", audioProperties["outputLayout"] ?? "?"),
                setting("message", "Output sample rate", (audioProperties["outputRate"] ?? "?") + " Hz"),
                setting("message", "Audio route", route.isEmpty ? "Unknown" : route),
                setting("message", "tvOS output / max", "\(session.outputNumberOfChannels) / \(session.maximumOutputNumberOfChannels)"),
                setting("message", "Native DD+ output", nativeDolbyVerified ? "Verified by player" : "Not verified"),
                setting("message", "TrueHD spatial beta", spatialPhase == .active ? "7.1.4 APAC" : (spatialPhase == .preparing ? "Preparing" : "Off")),
                setting("message", "Rendered spatial buffer", spatialPhase != .off ? String(format: "%.1f s", spatialSession?.queuedSeconds ?? 0) : "—"),
                setting("message", "TrueHD read-ahead", spatialPhase != .off ? String(format: "%.1f s", spatialSession?.compressedSeconds ?? 0) : "—"),
                setting("message", "MPV audio decoder", spatialPCMDisabled ? "Paused for spatial output" : "Normal"),
                setting("message", "Atmos source", immersiveSourcePossible ? "Possible" : "Not identified"),
                setting("message", "PCM effects", activeAudioFilter.isEmpty ? "Off" : (audioFilterVerified ? "Active" : "Accepted"))
            ]
            if let failure = spatialLastFailure {
                rows.append(setting("message", "Last TrueHD fallback", failure))
            }
            return rows
        case .speakerTest:
            let names = speakerTestChannels == 8 ? NuvioSpeakerTest.names71 : NuvioSpeakerTest.names51
            return [setting("back", "‹ Diagnostics"),
                    setting("testlayout", "Test layout", speakerTestChannels == 8 ? "7.1" : "5.1")] +
                names.enumerated().map { setting("test-\($0.offset)", $0.element, "Play") }
        }
    }

    private func refreshAudioSettingsRows() {
        guard toolPanel == .audio else { return }
        trackChoices = audioSettingsRows()
        choiceIndex = min(choiceIndex, max(0, trackChoices.count - 1))
        renderTrackPanel()
    }
    private func showAudioPage(_ page: AudioPage, selection: Int = 0) {
        stopSpeakerTest(resume: true)
        audioPage = page
        choiceIndex = selection
        if page == .diagnostics { scheduleAudioMetadata() }
        if page == .tracks {
            trackRefreshID += 1
            loadTracks(request: trackRefreshID)
        }
        refreshAudioSettingsRows()
    }
    private func backAudioPage() {
        switch audioPage {
        case .equalizer: showAudioPage(.mix, selection: 6)
        case .speakerTest: showAudioPage(.diagnostics, selection: 1)
        case .tracks: showAudioPage(.main, selection: 0)
        case .presets: showAudioPage(.main, selection: 1)
        case .mix: showAudioPage(.main, selection: 4)
        case .output: showAudioPage(.main, selection: 5)
        case .diagnostics: showAudioPage(.main, selection: 6)
        case .main: break
        }
    }

    private func setAudioDelay(_ milliseconds: Int) {
        guard let core, !audioSettingsBusy else { return }
        if spatialPhase == .preparing {
            audioSettingsMessage = "Wait for spatial audio to finish preparing."
            refreshAudioSettingsRows()
            return
        }
        let previous = audioDelayMs
        let next = max(-1000, min(1000, milliseconds))
        audioSettingsBusy = true
        audioDelayMs = next
        audioSettingsMessage = ""
        refreshAudioSettingsRows()
        core.setPropertyAsync("audio-delay", value: String(Double(next) / 1000)) { [weak self, weak core] result in
            guard let self, let core, self.core === core else { return }
            self.audioSettingsBusy = false
            if case .failure = result {
                self.audioDelayMs = previous
                self.audioSettingsMessage = "Audio delay not supported"
            }
            self.refreshAudioSettingsRows()
            self.drainAudioChanges()
            self.applyAudioMix()
        }
    }
    private func changeAudioSetting(_ id: String, direction: Int, selected: Bool = false) {
        guard let core else { return }
        if id == "setting-spatial" {
            hasSelectedPreferredAudio = true
            nativeDolbyFallbackTrackID = nil
            automaticSpatialAttempt = nil
            requestSpatialAudio(selected ? spatialPhase == .off : direction > 0)
            return
        }
        if id == "setting-native" {
            // A manual toggle is authoritative for this video only; the saved
            // automatic preference is separate and applies to the next title.
            hasSelectedPreferredAudio = true
            nativeDolbyFallbackTrackID = nil
            automaticSpatialAttempt = nil
            requestNativeDolby(selected ? !nativeDolbyRequested : direction > 0)
            return
        }
        if id == "setting-message" { return }
        if id == "setting-back" { if selected { backAudioPage() }; return }
        if id == "setting-tracks" { if selected { showAudioPage(.tracks) }; return }
        if id == "setting-outputpage" { if selected { showAudioPage(.output) }; return }
        if id == "setting-preset" && selected { showAudioPage(.presets); return }
        if id.hasPrefix("setting-preset-"), let raw = Int(id.dropFirst("setting-preset-".count)),
           let preset = NuvioAudioPreset(rawValue: raw) {
            if selected {
                guard !audioSettingsBusy, !audioTrackChangeBusy else { return }
                audioSettingsMessage = ""
                audioPreset = preset
                saveMixAndApply()
                showAudioPage(.main, selection: 1)
            }
            return
        }
        if id == "setting-mix" { if selected { showAudioPage(.mix) }; return }
        if id == "setting-eq" { if selected { showAudioPage(.equalizer) }; return }
        if id == "setting-diagnostics" { if selected { showAudioPage(.diagnostics) }; return }
        if id == "setting-speakers" { if selected { showAudioPage(.speakerTest) }; return }
        if id == "setting-refreshdiagnostics" { if selected { scheduleAudioMetadata() }; return }
        if id.hasPrefix("setting-test-"), let index = Int(id.dropFirst("setting-test-".count)) {
            if selected { testSpeaker(index) }
            return
        }
        guard !audioSettingsBusy, !audioTrackChangeBusy else { return }
        audioSettingsMessage = ""
        switch id {
        case "setting-testlayout":
            stopSpeakerTest(resume: true)
            speakerTestChannels = speakerTestChannels == 6 ? 8 : 6
        case "setting-preset":
            let count = NuvioAudioPreset.allCases.count
            audioPreset = NuvioAudioPreset(rawValue: (audioPreset.rawValue + direction + count) % count) ?? .original
            saveMixAndApply()
        case "setting-output":
            hasSelectedPreferredAudio = true
            nativeDolbyFallbackTrackID = nil
            automaticSpatialAttempt = nil
            if spatialPhase != .off { stopSpatialAudio(message: "Using decoded PCM for channel layout changes.") }
            let previous = audioOutput
            let count = NuvioAudioOutput.allCases.count
            let next = NuvioAudioOutput(rawValue: (previous.rawValue + direction + count) % count) ?? .system
            if nativeDolbyRequested {
                // Layout selections are PCM-only. Keep the new preference and
                // reapply it after returning from native Dolby.
                audioOutput = next
                UserDefaults.standard.set(next.rawValue, forKey: "Nuvio.AudioOutput")
                requestNativeDolby(false)
                return
            }
            guard !audioSettingsBusy, !audioTrackChangeBusy else { return }
            audioOutput = next
            audioSettingsBusy = true
            let value = audioOutputValue(next)
            lastAdaptiveLayout = value
            refreshAudioSettingsRows()
            core.setPropertyAsync("audio-channels", value: value) { [weak self, weak core] result in
                guard let self, let core, self.core === core else { return }
                self.audioSettingsBusy = false
                if case .success = result {
                    UserDefaults.standard.set(next.rawValue, forKey: "Nuvio.AudioOutput")
                } else {
                    self.audioOutput = previous
                    self.audioSettingsMessage = "Output rejected; previous layout retained"
                    core.setProperty("audio-channels", value: self.audioOutputValue(previous))
                }
                self.scheduleAudioMetadata()
                self.refreshAudioSettingsRows()
                self.drainAudioChanges()
            }
        case "setting-quality":
            audioAutoQuality = selected ? !audioAutoQuality : direction > 0
            UserDefaults.standard.set(audioAutoQuality, forKey: "Nuvio.AutoAudioQuality")
        case "setting-autospatial":
            autoTrueHDAtmos = selected ? !autoTrueHDAtmos : direction > 0
            UserDefaults.standard.set(autoTrueHDAtmos, forKey: "Nuvio.AutoTrueHDAtmos")
            // The startup preference applies to the next video. The manual
            // TrueHD switch remains authoritative for the current one.
        case "setting-autonative":
            autoNativeDolby = selected ? !autoNativeDolby : direction > 0
            UserDefaults.standard.set(autoNativeDolby, forKey: "Nuvio.AutoNativeDolby")
            // Enabling explicitly can try the current video, but respect its
            // selected language and do not repeat the automatic English choice.
            if autoNativeDolby && !nativeDolbyRequested && spatialPhase == .off {
                automaticSpatialAttempt = nil
                hasSelectedPreferredAudio = false
                scheduleStartupAudioSelection(nativeOnly: true)
            }
        case "setting-delay": setAudioDelay(audioDelayMs + direction * 25)
        case "setting-center", "setting-surround", "setting-dialogue", "setting-quiet",
             "setting-leveling", "setting-resetmix", "setting-reseteq":
            var mix = effectiveAudioMix
            switch id {
            case "setting-center": mix.center = selected ? 0 : NuvioAudioMix.clamp(mix.center + direction)
            case "setting-surround": mix.surround = selected ? 0 : NuvioAudioMix.clamp(mix.surround + direction)
            case "setting-dialogue": mix.presence = selected ? !mix.presence : direction > 0
            case "setting-quiet": mix.compression = selected ? !mix.compression : direction > 0
            case "setting-leveling": mix.leveling = selected ? !mix.leveling : direction > 0
            case "setting-resetmix": if selected { mix = NuvioAudioMix() }
            case "setting-reseteq": if selected { mix.bands = NuvioAudioMix().bands }
            default: break
            }
            customMix = mix.sanitized()
            audioPreset = .custom
            saveMixAndApply()
        default:
            if id.hasPrefix("setting-band-"), let index = Int(id.dropFirst("setting-band-".count)) {
                var mix = effectiveAudioMix
                guard mix.bands.indices.contains(index) else { return }
                mix.bands[index] = selected ? 0 : NuvioAudioMix.clamp(mix.bands[index] + direction)
                customMix = mix
                audioPreset = .custom
                saveMixAndApply()
            }
        }
        refreshAudioSettingsRows()
    }

    private func saveMixAndApply() {
        hasSelectedPreferredAudio = true
        nativeDolbyFallbackTrackID = nil
        automaticSpatialAttempt = nil
        customMix.saveCustom()
        UserDefaults.standard.set(audioPreset.rawValue, forKey: "Nuvio.AudioPreset")
        if spatialPhase != .off { stopSpatialAudio(message: "Using decoded PCM for sound presets.") }
        if nativeDolbyRequested && audioPreset != .original {
            requestNativeDolby(false)
        } else {
            applyAudioMix()
        }
    }
    private func applyAudioMix() {
        audioMixRequest += 1
        let request = audioMixRequest
        guard let core, !audioMixBusy, !audioTrackChangeBusy, !audioSettingsBusy,
              spatialPhase == .off, !waitingForFirstFrame, !displayNegotiationPending else { return }
        guard audioSourceKnown || audioEffectsProtected || effectiveAudioMix == NuvioAudioMix() else { return }
        let sampleRate = Int(audioProperties["inputRate"] ?? "") ?? 48000
        let graph = audioEffectsProtected ? "" : effectiveAudioMix.filter(layout: audioSourceLayout, sampleRate: sampleRate)
        guard graph != activeAudioFilter || audioMixFailed else { refreshAudioSettingsRows(); return }
        audioMixBusy = true
        audioMixFailed = false
        audioFilterVerified = false
        refreshAudioSettingsRows()
        core.setPropertyAsync("af", value: graph) { [weak self, weak core] result in
            guard let self, let core, self.core === core else { return }
            self.audioMixBusy = false
            switch result {
            case .success:
                self.activeAudioFilter = graph
                if !graph.isEmpty {
                    core.getPropertyAsync("af") { [weak self, weak core] result in
                        guard let self, let core, self.core === core, self.activeAudioFilter == graph else { return }
                        self.audioFilterVerified = ((try? result.get()) ?? "").contains("nuvio-audio")
                        self.refreshAudioSettingsRows()
                    }
                }
            case .failure(let error):
                self.activeAudioFilter = ""
                self.audioMixFailed = true
                self.audioSettingsMessage = "PCM effect rejected: " + error.localizedDescription
                core.setProperty("af", value: "")
            }
            self.refreshAudioSettingsRows()
            if self.pendingNativeMode != nil || self.pendingAudioTrackID != nil {
                self.drainAudioChanges()
            } else if self.audioMixRequest != request { self.applyAudioMix() }
        }
    }
    private func selectAudioTrack(_ id: String, completion: ((Bool) -> Void)? = nil) {
        guard let core else { completion?(false); return }
        if spatialPhase != .off { stopSpatialAudio(message: "Audio track changed; returned to PCM.") }
        // Serialize audio filter updates and track selection. A pan graph
        // authored for a 7.1 source must never leak into a stereo track.
        if audioMixBusy || audioTrackChangeBusy || audioSettingsBusy {
            if let completion { completion(false) } else { pendingAudioTrackID = id }
            return
        }
        if nativeDolbyRequested, let codec = audioTrackMetadata[id]?["codec"],
           !NuvioImmersiveAudio.nativeDolbyCodec(codec) {
            if let completion { completion(false); return }
            pendingAudioTrackID = id
            requestNativeDolby(false)
            return
        }
        audioTrackChangeBusy = true
        audioSourceKnown = false
        audioSourceLayout = ""
        audioMetadataRequest += 1
        audioMixRequest += 1
        core.setPropertyAsync("af", value: "") { [weak self, weak core] result in
            guard let self, let core, self.core === core else { return }
            if case .failure = result {
                self.audioTrackChangeBusy = false
                self.audioSettingsMessage = "Could not remove old PCM filter; track unchanged"
                self.pendingAudioTrackID = nil
                self.scheduleAudioMetadata()
                self.refreshAudioSettingsRows()
                self.drainAudioChanges()
                completion?(false)
                return
            }
            self.activeAudioFilter = ""
            core.setPropertyAsync("aid", value: id) { [weak self, weak core] result in
                guard let self, let core, self.core === core else { return }
                self.audioTrackChangeBusy = false
                if case .failure = result {
                    self.audioSettingsMessage = "Audio track rejected; previous selection retained"
                    self.scheduleAudioMetadata()
                    self.refreshAudioSettingsRows()
                    self.drainAudioChanges()
                    completion?(false)
                    return
                }
                self.audioTrackChoices = self.audioTrackChoices.map {
                    TrackChoice(id: $0.id, caption: $0.caption, selected: $0.id == id, value: $0.value)
                }
                self.audioSettingsMessage = ""
                self.audioFilterVerified = false
                self.scheduleAudioMetadata()
                if self.nativeDolbyRequested {
                    self.nativeDolbyVerified = false
                    self.nativeDolbyOperation += 1
                    self.verifyNativeDolby(operation: self.nativeDolbyOperation, attempt: 0)
                }
                self.refreshAudioSettingsRows()
                self.drainAudioChanges()
                completion?(true)
            }
        }
    }
    private func scheduleAudioMetadata() {
        guard let core, !audioTrackChangeBusy, !spatialPCMDisabled else { return }
        audioMetadataRequest += 1
        let request = audioMetadataRequest
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self, weak core] in
            guard let self, let core, self.core === core, self.audioMetadataRequest == request, !self.audioTrackChangeBusy, !self.spatialPCMDisabled else { return }
            let keys = [
                ("codecName", "audio-codec-name"), ("codec", "current-tracks/audio/codec"),
                ("trackID", "current-tracks/audio/id"), ("driver", "current-ao"),
                ("title", "current-tracks/audio/title"), ("profile", "current-tracks/audio/codec-desc"),
                ("layout", "audio-params/hr-channels"), ("layoutRaw", "audio-params/channels"),
                ("inputRate", "audio-params/samplerate"), ("inputFormat", "audio-params/format"),
                ("outputLayout", "audio-out-params/hr-channels"), ("outputRate", "audio-out-params/samplerate"),
                ("outputFormat", "audio-out-params/format")
            ]
            var values: [String: String] = [:]
            let group = DispatchGroup()
            for (name, property) in keys {
                group.enter()
                core.getPropertyAsync(property) { result in
                    if case .success(let value) = result, let value { values[name] = value }
                    group.leave()
                }
            }
            group.notify(queue: .main) { [weak self, weak core] in
                guard let self, let core, self.core === core, self.audioMetadataRequest == request, !self.audioTrackChangeBusy, !self.spatialPCMDisabled else { return }
                self.audioProperties = values
                if let id = values["trackID"] {
                    self.audioTrackChoices = self.audioTrackChoices.map {
                        TrackChoice(id: $0.id, caption: $0.caption, selected: $0.id == id, value: $0.value)
                    }
                }
                let codec = (values["codec"] ?? "") + " " + (values["codecName"] ?? "")
                self.audioSourceKnown = !codec.trimmingCharacters(in: .whitespaces).isEmpty
                self.immersiveSourcePossible = NuvioImmersiveAudio.hint(codec: codec,
                    title: values["title"] ?? "", profile: values["profile"] ?? "")
                let human = values["layout"] ?? ""
                self.audioSourceLayout = NuvioAudioMix.channelMap(human) != nil ? human : (values["layoutRaw"] ?? human)
                self.applyAudioMix()
                self.refreshAudioSettingsRows()
            }
        }
    }
    private func audioRouteChanged() {
        stopSpeakerTest(resume: true)
        guard let core else { return }
        if spatialPhase != .off { scheduleAudioMetadata(); return }
        if audioOutput == .adaptive && !nativeDolbyRequested {
            let next = audioOutputValue(.adaptive)
            if lastAdaptiveLayout != next {
                lastAdaptiveLayout = next
                core.setPropertyAsync("audio-channels", value: next) { [weak self, weak core] result in
                    guard let self, let core, self.core === core else { return }
                    if case .failure = result {
                        core.setProperty("audio-channels", value: "auto-safe")
                        self.audioSettingsMessage = "Route adaptive rejected; system auto requested"
                    }
                    self.scheduleAudioMetadata()
                }
            }
        }
        scheduleAudioMetadata()
    }

    private func testSpeaker(_ index: Int) {
        if audioEffectsProtected {
            audioSettingsMessage = "Switch spatial / native Dolby off before testing PCM speakers."
            refreshAudioSettingsRows()
            return
        }
        guard let core, !speakerTestInProgress, !audioMixBusy, !audioTrackChangeBusy,
              !isPreparingPlayback, !waitingForFirstFrame, !displayNegotiationPending,
              targetSeconds == nil, mainFramePreviewOrigin == nil,
              let data = NuvioSpeakerTest.wav(channels: speakerTestChannels, selected: index) else { return }
        speakerTestGeneration += 1
        let generation = speakerTestGeneration
        speakerTestInProgress = true
        speakerTestWasPlaying = playing
        let names = speakerTestChannels == 8 ? NuvioSpeakerTest.names71 : NuvioSpeakerTest.names51
        audioSettingsMessage = "Testing " + names[index]
        refreshAudioSettingsRows()
        core.setPropertyAsync("pause", value: "yes") { [weak self, weak core] result in
            guard let self, let core, self.core === core,
                  self.speakerTestGeneration == generation else { return }
            if case .failure = result {
                self.audioSettingsMessage = "Could not pause playback for speaker test"
                self.stopSpeakerTest(resume: true)
                return
            }
            do {
                let tone = try AVAudioPlayer(data: data)
                self.speakerTestPlayer = tone
                tone.volume = 0.5
                guard tone.play() else { throw NSError(domain: "NuvioSpeakerTest", code: 1) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    guard let self, self.speakerTestGeneration == generation else { return }
                    self.audioSettingsMessage = "Test complete • confirm sound at speaker"
                    self.stopSpeakerTest(resume: true)
                }
            } catch {
                self.audioSettingsMessage = "Multichannel test unavailable on this route"
                self.stopSpeakerTest(resume: true)
            }
        }
    }
    private func stopSpeakerTest(resume: Bool) {
        guard speakerTestInProgress else { return }
        speakerTestGeneration += 1
        speakerTestPlayer?.stop()
        speakerTestPlayer = nil
        speakerTestInProgress = false
        if resume && speakerTestWasPlaying { core?.setProperty("pause", value: "no") }
        speakerTestWasPlaying = false
        refreshAudioSettingsRows()
    }

    // TrueHD spatial output is intentionally separate from the compressed DD+
    // transport. MPV remains the video clock; its redundant PCM decoder is
    // disabled during spatial playback and restored on fallback.
    private func requestSpatialAudio(_ enabled: Bool, automatic: Bool = false) {
        if !enabled {
            stopSpatialAudio(message: "Returned to decoded PCM.")
            return
        }
        guard spatialPhase == .off else { return }
        guard #available(tvOS 26.0, *) else {
            if automatic { failSpatialAudio(message: "TrueHD spatial audio requires tvOS 26 or newer.") }
            else {
                audioSettingsMessage = "TrueHD spatial audio requires tvOS 26 or newer."
                refreshAudioSettingsRows()
            }
            return
        }
        guard let core, let url = link?.url, !isPreparingPlayback, !waitingForFirstFrame,
              !displayNegotiationPending, !audioSettingsBusy, !audioTrackChangeBusy, !audioMixBusy,
              !nativeDolbyRequested else {
            if automatic { failSpatialAudio(message: "TrueHD could not start.") }
            else {
                audioSettingsMessage = "Start playback and turn off Native Dolby (DD+) before enabling TrueHD spatial."
                refreshAudioSettingsRows()
            }
            return
        }
        stopSpeakerTest(resume: true)
        hasSelectedPreferredAudio = true
        spatialOperation += 1
        let operation = spatialOperation
        spatialLastFailure = nil
        spatialPhase = .preparing
        audioSettingsMessage = "Checking the selected TrueHD track…"
        refreshAudioSettingsRows()
        let keys = [
            ("id", "current-tracks/audio/id"), ("aid", "aid"),
            ("codec", "current-tracks/audio/codec"), ("codecName", "audio-codec-name"),
            ("sourceID", "current-tracks/audio/src-id"), ("title", "current-tracks/audio/title"),
            ("language", "current-tracks/audio/lang"), ("mute", "mute"),
            ("inputRate", "audio-params/samplerate"), ("layout", "audio-params/hr-channels"),
            ("demuxChannels", "current-tracks/audio/demux-channel-count"),
            ("demuxBitrate", "current-tracks/audio/demux-bitrate")
        ]
        var values = [String: String]()
        let group = DispatchGroup()
        for (key, property) in keys {
            group.enter()
            core.getPropertyAsync(property) { result in
                if case .success(let value) = result, let value { values[key] = value }
                group.leave()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.spatialOperation == operation, self.spatialSession == nil,
                  self.spatialPhase == .preparing else { return }
            self.failSpatialAudio(message: "Could not read audio track; using PCM.")
        }
        group.notify(queue: .main) { [weak self, weak core] in
            guard let self, let core, self.core === core, self.spatialOperation == operation else { return }
            let codec = values["codec"] ?? values["codecName"] ?? self.audioProperties["codec"] ?? ""
            guard let id = values["id"] ?? values["aid"], UInt64(id) != nil,
                  NuvioSpatialAudioPolicy.trueHD(codec),
                  !automatic || self.automaticSpatialAttempt?.trueHDTrackID == id else {
                self.failSpatialAudio(message: "Choose a TrueHD audio track first.")
                return
            }
            guard ["no", "false", "0"].contains((values["mute"] ?? "").lowercased()) else {
                self.failSpatialAudio(message: "Unmute the player before enabling spatial audio.")
                return
            }
            self.spatialTrackID = id
            self.audioProperties["codec"] = codec
            self.audioProperties["trackID"] = id
            for key in ["title", "language", "inputRate", "layout", "demuxChannels", "demuxBitrate"] {
                if let value = values[key] { self.audioProperties[key] = value }
            }
            self.limitSpatialVideoReadAhead(core, operation: operation)
            self.spatialSession = NuvioSpatialAudioSession(url: url,
                sourceID: values["sourceID"].flatMap { UInt64($0) },
                title: values["title"], language: values["language"],
                onReady: { [weak self, weak core] in
                    guard let self, let core, self.core === core,
                          self.spatialOperation == operation else { return }
                    self.finishSpatialPreparation(core)
                }, onBuffering: { [weak self, weak core] in
                    guard let self, let core, self.core === core,
                          self.spatialOperation == operation else { return }
                    self.holdSpatialForBufferRefill(core)
                }, onFailure: { [weak self, weak core] reason in
                    guard let self, let core, self.core === core,
                          self.spatialOperation == operation else { return }
                    // A render failure racing a seek may belong to a now
                    // obsolete timeline. Try the final position once instead.
                    if self.spatialSeekOutstanding || self.spatialSeekRecovery.pending {
                        self.spatialWarmSeekTarget = nil
                        self.spatialWarmSeekStartedAt = nil
                        self.deferSpatialPreparationForSeek()
                        return
                    }
                    self.failSpatialAudio(message: reason + " Using PCM.")
                })
            self.prepareSpatialAtCurrentPosition()
        }
    }

    private var spatialSeekOutstanding: Bool {
        spatialMPVSeeking || targetSeconds != nil || mainFramePreviewOrigin != nil ||
            mainFramePreviewRestoreTarget != nil || committedSeekTarget != nil ||
            lockedSeekDirection != 0 || isTouchScrubbing
    }

    /// Hold the real video at the committed destination while TrueHD is
    /// re-primed. Preserve the viewer's play/pause intent across rapid skips.
    /// Thumbnail preview movement alone never installs this hold.
    private func holdSpatialForCommittedSeek(_ core: MpvPlayerCore, resume: Bool) {
        guard spatialPhase != .off else { return }
        if !spatialHolding {
            spatialResumeAfterHold = resume || !core.isPaused
            spatialHolding = true
        } else if resume {
            spatialResumeAfterHold = true
        }
        core.setProperty("pause", value: "yes")
    }

    private func invalidateSpatialWarmSeek() {
        guard spatialWarmSeekTarget != nil else { return }
        spatialWarmSeekTarget = nil
        spatialWarmSeekStartedAt = nil
        spatialPreparationID += 1
        spatialSession?.cancelPreparation()
    }

    private func warmSpatialSeek(at video: Double) {
        guard spatialActivatedOnce, spatialPCMDisabled, spatialHolding,
              spatialSeekRecovery.pending, let session = spatialSession,
              video.isFinite else { return }
        let target = NuvioSpatialAudioPolicy.presentationTime(video: video, delayMs: audioDelayMs)
        spatialWarmSeekTarget = target
        spatialWarmSeekStartedAt = ProcessInfo.processInfo.systemUptime
        session.prepare(at: target, fastSeek: true)
        audioSettingsMessage = "Seeking… preparing TrueHD audio alongside video"
        refreshAudioSettingsRows()
    }

    /// Only reuse prepared audio when MPV confirms its destination. The
    /// tolerance is small enough to keep sound and picture aligned; on a
    /// different keyframe, re-prime from the actual position using the cache.
    private func finishWarmSpatialSeekIfPossible(_ core: MpvPlayerCore) -> Bool {
        guard let target = spatialWarmSeekTarget, let session = spatialSession else { return false }
        let actual = NuvioSpatialAudioPolicy.presentationTime(video: core.timePos, delayMs: audioDelayMs)
        let now = ProcessInfo.processInfo.systemUptime
        guard abs(actual - target) <= 0.16,
              now - (spatialWarmSeekStartedAt ?? now) < 40 else {
            invalidateSpatialWarmSeek()
            return false
        }
        spatialWarmSeekTarget = nil
        spatialWarmSeekStartedAt = nil
        spatialSeekRecovery.reset()
        let operation = spatialOperation
        let preparationID = spatialPreparationID
        if session.ready {
            finishSpatialPreparation(core)
        } else {
            audioSettingsMessage = "Resuming TrueHD Atmos after seek…"
            refreshAudioSettingsRows()
            DispatchQueue.main.asyncAfter(deadline: .now() + 40) { [weak self, weak core] in
                guard let self, let core, self.core === core,
                      self.spatialOperation == operation, self.spatialPreparationID == preparationID,
                      self.spatialHolding, !self.spatialSeekRecovery.pending else { return }
                self.failSpatialAudio(message: "TrueHD audio seek timed out.")
            }
        }
        return true
    }

    private func deferSpatialPreparationForSeek() {
        guard spatialPhase != .off else { return }
        let first = spatialSeekRecovery.interrupt(now: ProcessInfo.processInfo.systemUptime)
        guard first else { return }
        spatialClockRestarts.reset()
        // Invalidate both the controller callbacks and the separate decoder's
        // generation. A late ready callback cannot activate the old timeline.
        // Keep the logical playback hold and its intended resume/pause state;
        // the seek controls still decide the destination.
        spatialPreparationID += 1
        spatialRefillAwaitingPause = false
        spatialSession?.cancelPreparation()
        spatialPhase = .preparing
        audioSettingsMessage = "Seeking… TrueHD Atmos will rebuffer automatically"
        refreshAudioSettingsRows()
    }

    private func prepareSpatialAtCurrentPosition() {
        guard let core, let session = spatialSession else { return }
        if spatialSeekOutstanding {
            deferSpatialPreparationForSeek()
            return
        }
        if spatialSeekRecovery.pending {
            guard spatialSeekRecovery.canRestart(now: ProcessInfo.processInfo.systemUptime,
                                                 seeking: false) else { return }
            if finishWarmSpatialSeekIfPossible(core) { return }
        } else if spatialHolding {
            return
        }
        let fastSeek = spatialSeekRecovery.pending && spatialActivatedOnce
        spatialPhase = .preparing
        // An interrupted hold remembers whether the viewer was playing before
        // preparation. Do not mistake our own pause for the user's intention.
        if !spatialHolding { spatialResumeAfterHold = !core.isPaused }
        spatialSeekRecovery.reset()
        spatialHolding = true
        spatialRefillAwaitingPause = false
        session.suspend()
        audioSettingsMessage = fastSeek ? "Resuming TrueHD Atmos after seek…" : "Preparing TrueHD Atmos · playback will continue when ready"
        refreshAudioSettingsRows()
        let operation = spatialOperation
        spatialPreparationID += 1
        let preparationID = spatialPreparationID
        let timeout: TimeInterval = 44
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self, weak core] in
            guard let self, let core, self.core === core, self.spatialOperation == operation,
                  self.spatialPreparationID == preparationID, self.spatialHolding,
                  !self.spatialSeekRecovery.pending else { return }
            self.failSpatialAudio(message: "Spatial audio timed out; using PCM.")
        }
        core.setPropertyAsync("pause", value: "yes") { [weak self, weak core] result in
            guard let self, let core, self.core === core, self.spatialOperation == operation,
                  self.spatialPreparationID == preparationID, self.spatialHolding,
                  !self.spatialSeekRecovery.pending else { return }
            if self.spatialSeekOutstanding {
                self.deferSpatialPreparationForSeek()
                return
            }
            if case .failure = result {
                self.failSpatialAudio(message: "Could not pause video for spatial synchronization.")
                return
            }
            self.prepareSpatialVideoOnly(core, operation: operation, preparationID: preparationID, fastSeek: fastSeek)
        }
    }

    /// Give the sidecar's range reader a head start on demanding remuxes
    /// instead of allowing MPV to monopolize the connection. Restore the
    /// original cache option on fallback or when leaving the player.
    private func limitSpatialVideoReadAhead(_ core: MpvPlayerCore, operation: Int) {
        guard spatialSavedCacheSeconds == nil else { return }
        core.getPropertyAsync("options/cache-secs") { [weak self, weak core] result in
            guard let self, let core, self.core === core, self.spatialOperation == operation,
                  self.spatialPhase != .off, self.spatialSavedCacheSeconds == nil,
                  case .success(let raw) = result, let raw,
                  let seconds = Double(raw), seconds.isFinite, seconds > 12 else { return }
            self.spatialSavedCacheSeconds = raw
            self.spatialReadAhead = NuvioSpatialReadAheadPolicy()
            self.applySpatialVideoReadAhead(core, target: self.spatialReadAhead.target)
        }
    }

    private func applySpatialVideoReadAhead(_ core: MpvPlayerCore, target: Double) {
        guard let saved = spatialSavedCacheSeconds, let original = Double(saved) else { return }
        let value = min(original, target)
        guard spatialAppliedCacheSeconds != value else { return }
        spatialAppliedCacheSeconds = value
        core.setProperty("options/cache-secs", value: String(value))
    }

    private func prepareSpatialVideoOnly(_ core: MpvPlayerCore, operation: Int, preparationID: Int, fastSeek: Bool) {
        func begin() {
            guard self.core === core, self.spatialOperation == operation,
                  self.spatialPreparationID == preparationID, self.spatialHolding,
                  !self.spatialSeekRecovery.pending else { return }
            if self.spatialSeekOutstanding {
                self.deferSpatialPreparationForSeek()
                return
            }
            let position = NuvioSpatialAudioPolicy.presentationTime(video: core.timePos, delayMs: self.audioDelayMs)
            self.spatialSession?.prepare(at: position, fastSeek: fastSeek)
        }
        if spatialPCMDisabled { begin(); return }
        // Mute before changing aid. Keep the original track ID and restore
        // on any failure, explicit mode change or exit. If the command is
        // rejected, still try the existing muted-PCM spatial path.
        spatialMuteInstalled = true
        core.setPropertyAsync("mute", value: "yes") { [weak self, weak core] result in
            guard let self, let core, self.core === core, self.spatialOperation == operation,
                  self.spatialPreparationID == preparationID, self.spatialHolding,
                  !self.spatialSeekRecovery.pending else { return }
            if case .failure = result {
                self.failSpatialAudio(message: "Could not isolate spatial audio.")
                return
            }
            self.spatialPCMDisabled = true
            self.audioMetadataRequest += 1
            core.setPropertyAsync("aid", value: "no") { [weak self, weak core] result in
                guard let self, let core, self.core === core, self.spatialOperation == operation else { return }
                if case .failure = result { self.spatialPCMDisabled = false }
                begin()
            }
        }
    }

    /// Keep the existing decoder and range reader alive while both clocks
    /// pause. A brief data starvation should not discard the Atmos session.
    private func holdSpatialForBufferRefill(_ core: MpvPlayerCore) {
        guard spatialPhase == .active, !spatialHolding, spatialSession != nil else { return }
        if spatialSeekOutstanding {
            deferSpatialPreparationForSeek()
            return
        }
        spatialPhase = .preparing
        spatialHolding = true
        spatialResumeAfterHold = !core.isPaused
        spatialRefillAwaitingPause = true
        spatialPreparationID += 1
        let preparationID = spatialPreparationID
        let operation = spatialOperation
        audioSettingsMessage = "Buffering TrueHD Atmos · playback will resume automatically"
        refreshAudioSettingsRows()
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self, weak core] in
            guard let self, let core, self.core === core, self.spatialOperation == operation,
                  self.spatialPreparationID == preparationID, self.spatialHolding,
                  !self.spatialSeekRecovery.pending else { return }
            self.failSpatialAudio(message: "TrueHD Atmos could not refill its audio buffer.")
        }
        core.setPropertyAsync("pause", value: "yes") { [weak self, weak core] result in
            guard let self, let core, self.core === core, self.spatialOperation == operation,
                  self.spatialPreparationID == preparationID, self.spatialHolding,
                  !self.spatialSeekRecovery.pending else { return }
            if self.spatialSeekOutstanding {
                self.deferSpatialPreparationForSeek()
                return
            }
            self.spatialRefillAwaitingPause = false
            if case .failure = result {
                self.failSpatialAudio(message: "Could not pause video to refill spatial audio.")
                return
            }
            if self.spatialSession?.ready == true { self.finishSpatialPreparation(core) }
        }
    }

    private func finishSpatialPreparation(_ core: MpvPlayerCore) {
        guard spatialHolding, spatialPhase == .preparing, spatialSession?.ready == true,
              !spatialRefillAwaitingPause, !spatialSeekRecovery.pending else { return }
        if spatialSeekOutstanding {
            deferSpatialPreparationForSeek()
            return
        }
        let operation = spatialOperation
        let preparationID = spatialPreparationID
        func finish() {
            guard self.core === core, self.spatialOperation == operation,
                  self.spatialPreparationID == preparationID, self.spatialHolding,
                  !self.spatialSeekRecovery.pending else { return }
            if self.spatialSeekOutstanding {
                self.deferSpatialPreparationForSeek()
                return
            }
            let resume = self.spatialResumeAfterHold
            self.spatialHolding = false
            self.spatialResumeAfterHold = false
            self.spatialPhase = .active
            self.spatialActivatedOnce = true
            self.automaticSpatialAttempt?.activated = true
            self.audioSettingsMessage = ""
            if resume {
                core.setProperty("pause", value: "no")
                self.playing = true
            } else if !core.isPaused {
                // A seek can briefly unpause the decoder; honor a deliberate
                // pause requested while the new spatial buffer was preparing.
                core.setProperty("pause", value: "yes")
                self.playing = false
            }
            self.refreshAudioSettingsRows()
        }
        // With the MPV track disabled there is no other audio device to
        // reconfigure during every refill or seek.
        if spatialPCMDisabled { finish(); return }
        spatialMuteInstalled = true
        core.setPropertyAsync("mute", value: "yes") { [weak self, weak core] result in
            guard let self, let core, self.core === core,
                  self.spatialOperation == operation, self.spatialPreparationID == preparationID,
                  !self.spatialSeekRecovery.pending else { return }
            if case .success = result { finish() }
            else { self.failSpatialAudio(message: "Could not isolate spatial audio; using PCM.") }
        }
    }

    func suspendSpatialAudioForBackground() {
        stopSpatialAudio(message: "Spatial audio stopped when the app left the foreground.")
    }

    private func stopSpatialAudio(message: String, resumeHeld: Bool = true, restorePCM: Bool = true) {
        automaticSpatialAttempt = nil
        guard spatialPhase != .off || spatialSession != nil || spatialMuteInstalled || spatialPCMDisabled else { return }
        let resume = resumeHeld && spatialHolding && spatialResumeAfterHold
        spatialOperation += 1
        spatialSession?.stop()
        spatialSession = nil
        spatialPhase = .off
        spatialActivatedOnce = false
        // Restore the original selected track BEFORE unmuting or attempting
        // the DD+ fallback. Commands share MPV's serial property queue.
        if spatialPCMDisabled, let id = spatialTrackID {
            core?.setProperty("aid", value: id)
        }
        spatialPCMDisabled = false
        if let value = spatialSavedCacheSeconds {
            core?.setProperty("options/cache-secs", value: value)
            spatialSavedCacheSeconds = nil
        }
        spatialAppliedCacheSeconds = nil
        spatialReadAhead = NuvioSpatialReadAheadPolicy()
        spatialClockRestarts.reset()
        spatialWarmSeekTarget = nil
        spatialWarmSeekStartedAt = nil
        spatialTrackID = nil
        spatialSeekRecovery.reset()
        spatialPreparationID += 1
        spatialRefillAwaitingPause = false
        spatialHolding = false
        spatialResumeAfterHold = false
        if spatialMuteInstalled {
            core?.setProperty("mute", value: "no")
            spatialMuteInstalled = false
        }
        if resume {
            core?.setProperty("pause", value: "no")
            playing = true
        }
        audioSettingsMessage = message
        refreshAudioSettingsRows()
        if resumeHeld && restorePCM {
            scheduleAudioMetadata()
            applyAudioMix()
        }
    }

    private func failSpatialAudio(message: String) {
        spatialLastFailure = message.replacingOccurrences(of: " Using PCM.", with: "")
        let plan = automaticSpatialAttempt
        stopSpatialAudio(message: message, restorePCM: plan == nil)
        guard let plan, plan.generation == playbackGeneration,
              plan.request == startupAudioRequest, core != nil else { return }
        automaticSpatialAttempt = plan
        continueAutomaticSpatialFallback(plan)
    }

    private func continueAutomaticSpatialFallback(_ plan: AutomaticSpatialAttempt, retry: Int = 0) {
        guard automaticSpatialAttempt?.request == plan.request,
              plan.generation == playbackGeneration, plan.request == startupAudioRequest,
              spatialPhase == .off, !nativeDolbyRequested, core != nil else { return }
        if audioSettingsBusy || audioTrackChangeBusy || audioMixBusy {
            if retry < 12 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.continueAutomaticSpatialFallback(plan, retry: retry + 1)
                }
            } else {
                automaticSpatialAttempt = nil
                scheduleAudioMetadata()
                applyAudioMix()
            }
            return
        }
        // Consume the plan before selecting another mode. An unsuccessful
        // DD+ negotiation uses the existing PCM recovery, never retries TrueHD.
        automaticSpatialAttempt = nil
        if autoNativeDolby, let nativeID = plan.nativeTrackID {
            nativeDolbyFallbackTrackID = plan.pcmTrackID
            audioSettingsMessage = "TrueHD Atmos unavailable; trying Native Dolby (DD+)"
            refreshAudioSettingsRows()
            switchDolbyTransport(true, trackID: nativeID, message: "")
        } else {
            if let pcmID = plan.pcmTrackID, pcmID != plan.trueHDTrackID {
                selectAudioTrack(pcmID)
            } else {
                scheduleAudioMetadata()
                applyAudioMix()
            }
        }
    }

    private func refreshSpatialAudio() {
        guard spatialPhase != .off, let core else { return }
        if spatialSeekOutstanding {
            deferSpatialPreparationForSeek()
            return
        }
        guard let session = spatialSession else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        let cacheTarget = spatialReadAhead.observe(now: uptime,
            active: spatialPhase == .active && session.ready,
            compressed: session.compressedSeconds, videoBuffering: spatialCachePaused)
        applySpatialVideoReadAhead(core, target: cacheTarget)
        if spatialSeekRecovery.pending {
            if spatialSeekRecovery.canRestart(now: ProcessInfo.processInfo.systemUptime, seeking: false) {
                prepareSpatialAtCurrentPosition()
            }
            return
        }
        if spatialHolding { return }
        if spatialCachePaused {
            session.suspend()
            return
        }
        let position = NuvioSpatialAudioPolicy.presentationTime(video: core.timePos, delayMs: audioDelayMs)
        if !session.synchronize(to: position, playing: !core.isPaused && playing) {
            if spatialClockRestarts.allow(now: uptime) {
                prepareSpatialAtCurrentPosition()
            } else {
                failSpatialAudio(message: "Repeated TrueHD timeline discontinuities; using fallback audio.")
            }
            return
        }
        if toolPanel == .audio && uptime - spatialLastUIUpdate > 1 {
            spatialLastUIUpdate = uptime
            refreshAudioSettingsRows()
        }
    }

    /// The exact pinned MPVKit includes an AVFoundation compressed E-AC-3
    /// output which hands the elementary stream to AVPlayer. This keeps our
    /// video decoder, seek previews and picture transforms. It is not raw
    /// HDMI bitstream and does not support TrueHD or DTS object metadata.
    private func setAudioOption(_ core: MpvPlayerCore, _ name: String, _ value: String,
                                completion: @escaping (Bool) -> Void) {
        core.setPropertyAsync(name, value: value) { [weak core] result in
            if case .success = result { completion(true); return }
            guard let core else { completion(false); return }
            core.setPropertyAsync("options/" + name, value: value) { result in
                if case .success = result { completion(true) } else { completion(false) }
            }
        }
    }

    private func requestNativeDolby(_ enabled: Bool) {
        if !enabled && !nativeDolbyRequested && pendingNativeMode == nil { return }
        if enabled && spatialPhase != .off { stopSpatialAudio(message: "Switching audio mode…") }
        guard let core, !isPreparingPlayback, !waitingForFirstFrame, !displayNegotiationPending else {
            audioSettingsMessage = "Wait until playback has started."
            refreshAudioSettingsRows()
            return
        }
        guard !audioSettingsBusy, !audioTrackChangeBusy, !audioMixBusy else {
            pendingNativeMode = enabled
            audioSettingsMessage = "Audio change queued…"
            refreshAudioSettingsRows()
            return
        }
        if !enabled {
            switchDolbyTransport(false, trackID: nativeDolbyFallbackTrackID,
                                 message: "PCM output restored")
            return
        }
        // Use the current DD+ track if possible. Otherwise choose an English
        // DD+ track (explicitly labelled Atmos takes precedence), never a
        // different language simply because its codec is compatible.
        hasSelectedPreferredAudio = true
        audioSettingsMessage = "Looking for a DD+ audio track…"
        refreshAudioSettingsRows()
        core.getPropertyAsync("current-tracks/audio/id") { [weak self, weak core] result in
            guard let self, let core, self.core === core else { return }
            let currentID = (try? result.get()) ?? self.audioProperties["trackID"]
            core.getPropertyAsync("current-tracks/audio/codec") { [weak self, weak core] codecResult in
            guard let self, let core, self.core === core else { return }
            let current = currentID.flatMap { self.audioTrackMetadata[$0] }
            let selectedCodec = (try? codecResult.get()) ?? current?["codec"] ?? self.audioProperties["codec"] ?? ""
            if NuvioImmersiveAudio.nativeDolbyCodec(selectedCodec) {
                self.switchDolbyTransport(true, trackID: currentID, message: "")
                return
            }
            let eligible = self.audioTrackMetadata.values.filter {
                NuvioImmersiveAudio.nativeDolbyCodec($0["codec"] ?? "") &&
                    NuvioAudioQuality.preferredEnglishScore($0) != nil
            }
            let best = eligible.max { lhs, rhs in
                let a = (NuvioImmersiveAudio.explicitlyAtmos(lhs["title"] ?? "") ? 10000 : 0) +
                    (NuvioAudioQuality.preferredEnglishScore(lhs) ?? 0)
                let b = (NuvioImmersiveAudio.explicitlyAtmos(rhs["title"] ?? "") ? 10000 : 0) +
                    (NuvioAudioQuality.preferredEnglishScore(rhs) ?? 0)
                return a < b
            }
            if let id = best?["id"] {
                self.switchDolbyTransport(true, trackID: id, message: "")
            } else {
                self.audioSettingsMessage = "Native Dolby requires a DD+ (E-AC-3) track. TrueHD/DTS use PCM."
                self.refreshAudioSettingsRows()
            }
            }
        }
    }

    private func switchDolbyTransport(_ enabled: Bool, trackID: String?, message: String) {
        guard let core else { return }
        guard !audioSettingsBusy, !audioTrackChangeBusy, !audioMixBusy else {
            pendingNativeMode = enabled
            return
        }
        nativeDolbyOperation += 1
        let operation = nativeDolbyOperation
        nativeDolbyRequested = enabled
        nativeDolbyVerified = false
        audioSettingsBusy = true
        audioTrackChangeBusy = true
        audioMetadataRequest += 1
        audioMixRequest += 1
        audioSettingsMessage = enabled ? "Switching to native Dolby audio…" : "Switching to PCM…"
        refreshAudioSettingsRows()

        core.getPropertyAsync("current-tracks/audio/id") { [weak self, weak core] result in
            guard let self, let core, self.core === core, self.nativeDolbyOperation == operation else { return }
            let previousID = (try? result.get()) ?? self.audioProperties["trackID"] ?? "auto"
            let target = trackID ?? previousID
            // Retry the same decoded audio track after changing decoder
            // negotiation. Removing aid first avoids stale PCM/IEC frames.
            var commands: [(String, String)] = [
                ("af", ""), ("aid", "no"), ("audio-spdif", enabled ? "eac3" : ""),
                ("ao", enabled ? "avfoundation,audiounit," : "")
            ]
            if !enabled { commands.append(("audio-channels", self.audioOutputValue(self.audioOutput))) }
            commands.append(("aid", target))
            func finish(_ success: Bool) {
                guard self.core === core, self.nativeDolbyOperation == operation else { return }
                self.audioSettingsBusy = false
                self.audioTrackChangeBusy = false
                self.activeAudioFilter = ""
                self.audioFilterVerified = false
                self.audioSourceKnown = false
                self.audioSourceLayout = ""
                if !enabled || !success { self.nativeDolbyFallbackTrackID = nil }
                if success {
                    self.audioSettingsMessage = enabled ? "Checking native Dolby output…" : message
                    self.scheduleAudioMetadata()
                    if enabled { self.verifyNativeDolby(operation: operation, attempt: 0) }
                } else {
                    self.nativeDolbyRequested = false
                    self.nativeDolbyVerified = false
                    self.audioSettingsMessage = "Native audio change rejected; attempted PCM recovery"
                    self.scheduleAudioMetadata()
                }
                self.refreshAudioSettingsRows()
                self.drainAudioChanges()
            }
            func recoverPCM() {
                // Even if one option is rejected, always re-enable the
                // original track. No unsupported compressed path remains on.
                self.setAudioOption(core, "audio-spdif", "") { _ in
                    self.setAudioOption(core, "ao", "") { _ in
                        self.setAudioOption(core, "audio-channels", self.audioOutputValue(self.audioOutput)) { _ in
                            core.setPropertyAsync("aid", value: self.nativeDolbyFallbackTrackID ?? previousID) { _ in finish(false) }
                        }
                    }
                }
            }
            func next(_ index: Int) {
                guard self.core === core, self.nativeDolbyOperation == operation else { return }
                if index == commands.count { finish(true); return }
                let (name, value) = commands[index]
                let done: (Bool) -> Void = { ok in
                    guard self.core === core, self.nativeDolbyOperation == operation else { return }
                    if ok { next(index + 1) } else { recoverPCM() }
                }
                if name == "af" || name == "aid" {
                    core.setPropertyAsync(name, value: value) { result in
                        if case .success = result { done(true) } else { done(false) }
                    }
                } else { self.setAudioOption(core, name, value, completion: done) }
            }
            next(0)
        }
    }

    private func verifyNativeDolby(operation: Int, attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 1.5 : 2.5)) { [weak self] in
            guard let self, let core = self.core, self.nativeDolbyRequested,
                  self.nativeDolbyOperation == operation else { return }
            core.getPropertyAsync("current-ao") { [weak self, weak core] driver in
                guard let self, let core, self.core === core, self.nativeDolbyOperation == operation else { return }
                core.getPropertyAsync("audio-out-params/format") { [weak self, weak core] format in
                    guard let self, let core, self.core === core, self.nativeDolbyOperation == operation else { return }
                    let driverName = (try? driver.get()) ?? ""
                    let outputFormat = (try? format.get()) ?? ""
                    if NuvioImmersiveAudio.nativeOutputVerified(driver: driverName, format: outputFormat) {
                        self.nativeDolbyVerified = true
                        self.nativeDolbyFallbackTrackID = nil
                        self.audioSettingsMessage = "Native DD+ active • verify Atmos on soundbar"
                        self.scheduleAudioMetadata()
                        self.refreshAudioSettingsRows()
                    } else if attempt < 2 {
                        self.verifyNativeDolby(operation: operation, attempt: attempt + 1)
                    } else {
                        self.switchDolbyTransport(false, trackID: self.nativeDolbyFallbackTrackID,
                            message: "Native DD+ not negotiated; PCM restored")
                    }
                }
            }
        }
    }

    private func drainAudioChanges() {
        guard !audioSettingsBusy, !audioTrackChangeBusy, !audioMixBusy else { return }
        if let mode = pendingNativeMode {
            pendingNativeMode = nil
            requestNativeDolby(mode)
        } else if let track = pendingAudioTrackID {
            pendingAudioTrackID = nil
            selectAudioTrack(track)
        }
    }

    // Select at most once per opened file, after the HDMI startup gate finishes.
    // The automatic Dolby attempt and English-quality selection share one inventory
    // so neither can undo the other. A manual audio choice cancels pending startup work.
    private func scheduleStartupAudioSelection(nativeOnly: Bool = false, attempt: Int = 0) {
        guard (autoNativeDolby || (!nativeOnly && (audioAutoQuality || autoTrueHDAtmos))), !hasSelectedPreferredAudio,
              !nativeDolbyRequested, spatialPhase == .off, let audioCore = core else { return }
        startupAudioRequest += 1
        let request = startupAudioRequest
        let generation = playbackGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0.75 : 0.5)) { [weak self, weak audioCore] in
            guard let self, let audioCore, self.core === audioCore,
                  self.playbackGeneration == generation, self.startupAudioRequest == request,
                  !self.hasSelectedPreferredAudio else { return }
            audioCore.getPropertyAsync("track-list/count") { [weak self, weak audioCore] result in
                guard let self, let audioCore, self.core === audioCore,
                      self.playbackGeneration == generation, self.startupAudioRequest == request,
                      !self.hasSelectedPreferredAudio else { return }
                let count = min(96, max(0, Int((try? result.get()) ?? "") ?? 0))
                guard count > 0 else {
                    if attempt < 2 { self.scheduleStartupAudioSelection(nativeOnly: nativeOnly, attempt: attempt + 1) }
                    return
                }
                let keys = ["type", "id", "lang", "title", "codec", "codec-desc", "selected",
                            "audio-channels", "demux-channel-count", "demux-channels", "demux-bitrate", "demux-samplerate"]
                var tracks = Array(repeating: [String: String](), count: count)
                var currentID: String?
                var container: String?
                var seekable: String?
                let group = DispatchGroup()
                group.enter()
                audioCore.getPropertyAsync("file-format") { result in
                    container = try? result.get()
                    group.leave()
                }
                group.enter()
                audioCore.getPropertyAsync("seekable") { result in
                    seekable = try? result.get()
                    group.leave()
                }
                group.enter()
                audioCore.getPropertyAsync("current-tracks/audio/id") { result in
                    currentID = try? result.get()
                    group.leave()
                }
                for index in 0..<count {
                    for key in keys {
                        group.enter()
                        audioCore.getPropertyAsync("track-list/\(index)/\(key)") { result in
                            if case .success(let value) = result, let value {
                                tracks[index][key] = value
                            }
                            group.leave()
                        }
                    }
                }
                group.notify(queue: .main) { [weak self, weak audioCore] in
                    guard let self, let audioCore, self.core === audioCore,
                          self.playbackGeneration == generation, self.startupAudioRequest == request,
                          !self.hasSelectedPreferredAudio else { return }
                    let selectedTrack = tracks.first(where: {
                        $0["type"] == "audio" && ["yes", "true", "1"].contains($0["selected"] ?? "")
                    })
                    let selectedID = currentID ?? selectedTrack?["id"]
                    self.applyStartupAudioSelection(tracks: tracks, currentID: selectedID,
                        container: container, seekable: seekable, core: audioCore, generation: generation,
                        request: request, nativeOnly: nativeOnly)
                }
            }
        }
    }

    private func applyStartupAudioSelection(tracks: [[String: String]], currentID: String?,
                                            container: String?, seekable: String?,
                                            core audioCore: MpvPlayerCore, generation: Int,
                                            request: Int, nativeOnly: Bool, retry: Int = 0) {
        guard core === audioCore, playbackGeneration == generation, startupAudioRequest == request,
              !hasSelectedPreferredAudio, !nativeDolbyRequested, spatialPhase == .off,
              !isPreparingPlayback, !waitingForFirstFrame, !displayNegotiationPending,
              !speakerTestInProgress else { return }
        if audioSettingsBusy || audioTrackChangeBusy || audioMixBusy {
            // A saved PCM preset may still be applying. Do not queue an automatic
            // mode change behind an unrelated manual request or fight the filter.
            if retry < 8 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak audioCore] in
                    guard let self, let audioCore else { return }
                    self.applyStartupAudioSelection(tracks: tracks, currentID: currentID,
                        container: container, seekable: seekable, core: audioCore, generation: generation,
                        request: request, nativeOnly: nativeOnly, retry: retry + 1)
                }
            }
            return
        }
        hasSelectedPreferredAudio = true
        audioTrackMetadata = Dictionary(tracks.compactMap { item -> (String, [String: String])? in
            guard item["type"] == "audio", let id = item["id"] else { return nil }
            return (id, item)
        }, uniquingKeysWith: { first, _ in first })
        let preferEnglish = audioAutoQuality && !nativeOnly
        var bestPCM: String?
        if preferEnglish {
            bestPCM = tracks.compactMap { track -> (id: String, score: Int)? in
                guard let score = NuvioAudioQuality.preferredEnglishScore(track),
                      let id = track["id"] else { return nil }
                return (id, score)
            }.max(by: { $0.score < $1.score })?.id
        }
        let canTrySpatial: Bool
        if #available(tvOS 26.0, *), let url = link?.url, autoTrueHDAtmos, !nativeOnly {
            let format = (container ?? "").lowercased()
            let mkv = format.contains("matroska") || format == "mkv" ||
                (format.isEmpty && url.pathExtension.lowercased() == "mkv")
            canTrySpatial = mkv && ["http", "https"].contains(url.scheme?.lowercased() ?? "") &&
                !["no", "false", "0"].contains((seekable ?? "").lowercased())
        } else { canTrySpatial = false }
        let choices = NuvioAutoDolbyPolicy.choices(tracks: tracks, currentID: currentID,
            preferEnglish: preferEnglish, tryTrueHD: canTrySpatial, tryNative: autoNativeDolby)
        if let trueHDID = choices.trueHD {
            let plan = AutomaticSpatialAttempt(generation: generation, request: request,
                trueHDTrackID: trueHDID, nativeTrackID: choices.nativeDDPlus, pcmTrackID: bestPCM ?? currentID)
            automaticSpatialAttempt = plan
            audioSettingsMessage = "Trying TrueHD Atmos (Beta)…"
            refreshAudioSettingsRows()
            let startSpatial: (Bool) -> Void = { [weak self, weak audioCore] accepted in
                guard let self, let audioCore, self.core === audioCore,
                      self.playbackGeneration == generation, self.startupAudioRequest == request,
                      self.automaticSpatialAttempt?.request == request else { return }
                if accepted { self.requestSpatialAudio(true, automatic: true) }
                else { self.failSpatialAudio(message: "TrueHD audio track could not be selected.") }
            }
            if trueHDID == currentID { startSpatial(true) }
            else {
                selectAudioTrack(trueHDID) { accepted in
                    guard accepted else { startSpatial(false); return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { startSpatial(true) }
                }
            }
        } else if let nativeID = choices.nativeDDPlus {
            nativeDolbyFallbackTrackID = bestPCM ?? currentID
            switchDolbyTransport(true, trackID: nativeID, message: "")
        } else if let bestPCM, bestPCM != currentID {
            // No compatible track (or the automatic preference is off):
            // retain the original English/PCM selection behavior.
            selectAudioTrack(bestPCM)
        }
    }

    private func subtitleMenuPrefix(selectedOff: Bool) -> [TrackChoice] {
        [
            TrackChoice(id: "no", caption: "Off (this video)", selected: selectedOff),
            TrackChoice(id: "permanent-subtitle-toggle",
                        caption: permanentlyDisableSubtitles
                            ? "Enable automatic subtitles for all videos"
                            : "Permanently disable subtitles for all videos",
                        selected: permanentlyDisableSubtitles)
        ]
    }

    private func loadTracks(request: Int) {
        guard let core else { return }
        let wanted: TrackKind = toolPanel == .audio ? .audio : .sub
        core.getPropertyAsync("track-list/count") { [weak self, weak core] result in
            guard let self, let core, self.core === core, self.trackRefreshID == request else { return }
            let count = min(96, max(0, Int((try? result.get()) ?? "") ?? 0))
            guard count > 0 else {
                guard self.toolPanel == (wanted == .audio ? .audio : .subtitles) else { return }
                self.trackChoices = wanted == .sub
                    ? self.subtitleMenuPrefix(selectedOff: true) : self.audioSettingsRows()
                self.renderTrackPanel()
                return
            }
            let keys = ["type", "id", "lang", "title", "codec", "selected", "audio-channels", "demux-channel-count", "demux-channels", "forced"]
            var values = Array(repeating: [String: String](), count: count)
            let group = DispatchGroup()
            for index in 0..<count {
                for key in keys {
                    group.enter()
                    core.getPropertyAsync("track-list/\(index)/\(key)") { result in
                        if case .success(let value) = result, let value {
                            values[index][key] = value
                        }
                        group.leave()
                    }
                }
            }
            group.notify(queue: .main) { [weak self, weak core] in
                guard let self, let core, self.core === core,
                      self.trackRefreshID == request else { return }
                var choices: [TrackChoice] = []
                if wanted == .sub {
                    let hasSelected = values.contains {
                        $0["type"] == "sub" && $0["selected"] == "yes"
                    }
                    choices.append(contentsOf: self.subtitleMenuPrefix(selectedOff: !hasSelected))
                }
                var ordinal = 0
                for value in values where value["type"] == wanted.rawValue {
                    ordinal += 1
                    guard let id = value["id"], !id.isEmpty else { continue }
                    let lang = value["lang"]?.isEmpty == false ? value["lang"]! : "Unknown"
                    let title = value["title"] ?? ""
                    let forced = ["yes", "true", "1"].contains((value["forced"] ?? "").lowercased())
                    let forcedText = forced && !title.lowercased().contains("forced") ? "Forced" : ""
                    let codec = (value["codec"] ?? "").uppercased()
                    let count = value["demux-channel-count"] ?? value["audio-channels"] ?? ""
                    let channels = value["demux-channels"] ?? (count.isEmpty ? "" : count + " ch")
                    let details = [lang, title, forcedText, codec, channels].filter { !$0.isEmpty }
                        .joined(separator: " · ")
                    choices.append(TrackChoice(id: id, caption: "\(ordinal). \(details)",
                                               selected: wanted == .audio && self.spatialPhase != .off
                                                    ? self.spatialTrackID == id : value["selected"] == "yes"))
                }
                guard self.toolPanel == (wanted == .audio ? .audio : .subtitles) else { return }
                if wanted == .audio {
                    self.audioTrackChoices = choices
                    self.audioTrackMetadata = Dictionary(values.compactMap { item -> (String, [String: String])? in
                        guard item["type"] == "audio", let id = item["id"] else { return nil }
                        return (id, item)
                    }, uniquingKeysWith: { first, _ in first })
                    self.refreshAudioSettingsRows()
                } else {
                    self.trackChoices = choices
                    self.choiceIndex = max(0, choices.firstIndex(where: { $0.selected }) ?? 0)
                    self.renderTrackPanel()
                }
            }
        }
    }

    // File Information reports the audio engine actually in use, including
    // the separate Apple spatial renderer while MPV is deliberately video-only.
    private var spatialOutputStatus: String {
        guard spatialPhase != .off else { return "Off" }
        guard let session = spatialSession else { return "Preparing / buffering" }
        if session.refilling { return "Refilling · decoder retained" }
        guard spatialPhase == .active else { return "Preparing / buffering" }
        if spatialCachePaused || session.waitingForVideoClock { return "Waiting for video clock" }
        return NuvioAudioInformation.spatialStatus(ready: session.ready, running: session.running,
            renderer: session.rendererState, activator: session.activatorRunning)
    }

    private var mediaAudioModeKey: String {
        "\(spatialPhase)-\(spatialTrackID ?? "")-\(spatialPCMDisabled)-\(nativeDolbyRequested)-\(nativeDolbyVerified)"
    }

    private var mediaInfoFooter: String {
        if infoPage == .audio {
            let route = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portName }.joined(separator: ", ")
            let note = spatialPhase != .off || nativeDolbyRequested
                ? "Receiver format: check the soundbar." : "Decoded audio output."
            return (route.isEmpty ? "" : "Route: " + route + " · ") + note + "\n" +
                infoPage.navigationHint + (infoRows.count > trackLabels.count ? "\nUp / Down: more audio details" : "")
        }
        if infoPage.isPicture {
            let note: String
            switch infoPage {
            case .pictureFormat: note = "Decoded values; submitted buffers are not the HDMI signal."
            case .pictureColor: note = "Mastering values are metadata, not measured TV brightness."
            case .picturePlayback: note = "Display mode is a request. Verify the TV's format indicator."
            default: note = ""
            }
            return note + "\n" + infoPage.navigationHint
        }
        let status = spatialPhase != .off ? spatialOutputStatus :
            (nativeDolbyRequested ? (nativeDolbyVerified ? "Native DD+ negotiated" : "Negotiating DD+") :
                (spatialLastFailure == nil ? "Decoded PCM" : "PCM fallback"))
        return status + "\n" + infoPage.navigationHint
    }

    private func moveMediaInfoPage(_ direction: Int, wrap: Bool = false) {
        guard toolPanel == .info else { return }
        let page = infoPage.moved(direction, wrap: wrap)
        guard page != infoPage else { showPanel(); return }
        infoPage = page
        infoScrollOffset = 0
        updateMediaInfoRows()
        renderTrackPanel()
        if page.isPicture && !infoLoadInFlight {
            loadMediaInfo(request: trackRefreshID)
        }
        showPanel()
    }

    private func scrollMediaInfo(_ direction: Int) {
        guard toolPanel == .info else { return }
        infoScrollOffset = max(0, min(max(0, infoRows.count - trackLabels.count), infoScrollOffset + direction))
        renderTrackPanel()
        showPanel()
    }

    private func refreshOpenMediaInformation() {
        guard toolPanel == .info else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - infoLastRefresh >= 0.8 else { return }
        infoLastRefresh = now
        // Picture drops/bitrate and decoder status change while the film
        // plays. Poll only while this panel is open, never on every frame.
        if !infoLoadInFlight &&
            (infoLoadedMode != mediaAudioModeKey || (infoPage.isPicture && now - infoLastPropertyPoll >= 4)) {
            loadMediaInfo(request: trackRefreshID)
        }
        if !infoVideoRows.isEmpty {
            updateMediaInfoRows()
            renderTrackPanel()
        }
    }

    private func mediaAudioLines(values: [String: String]) -> (source: String, output: String, details: [String]) {
        let spatial = spatialPhase != .off
        let sourceInfo = spatial ? spatialSession?.sourceInfo : nil
        let outputInfo = spatial ? spatialSession?.outputInfo : nil
        func nonempty(_ strings: String?...) -> String? {
            strings.compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        // Once the MPV decoder is off, its current-tracks and audio-params
        // properties intentionally disappear. Use the matched MKV track or
        // the metadata captured before switching, never the silent PCM path.
        let sourceCodec = NuvioAudioInformation.codec(spatial ?
            nonempty(sourceInfo?.codec, audioProperties["codec"], "TrueHD") :
            nonempty(values["Audio codec short"], values["Audio codec"]))
        let sourceLayout = spatial ?
            (sourceInfo.map { $0.channels > 0 ? "\($0.channels) ch" : "Channels not reported" } ??
                nonempty(audioProperties["layout"], audioProperties["demuxChannels"]) ?? "Channels pending") :
            (nonempty(values["Audio in"], values["Audio in raw"]) ?? "Channels not reported")
        let inputRate = spatial ? (sourceInfo?.sampleRate ?? Double(audioProperties["inputRate"] ?? "")) :
            Double(values["Audio source rate"] ?? "")
        let source = [sourceCodec, sourceLayout, NuvioAudioInformation.sampleRate(inputRate)].joined(separator: " · ")
        let name = spatial ? nonempty(sourceInfo?.title, audioProperties["title"]) : nonempty(values["Audio track"])
        let language = spatial ? nonempty(sourceInfo?.language, audioProperties["language"]) : nonempty(values["Audio language"])
        let track = [language, name].compactMap { $0 }.joined(separator: " · ")
        let sourceBitrate = spatial ? Double(audioProperties["demuxBitrate"] ?? "") : Double(values["Audio bitrate"] ?? "")
        let estimated = spatial ? spatialSession?.sourceBitrateEstimate : nil
        let sourceBitrateText = (sourceBitrate ?? 0) > 0 ? NuvioAudioInformation.bitrate(sourceBitrate) :
            (estimated.map { "~" + NuvioAudioInformation.bitrate($0) + " (estimate)" } ?? "Not reported")
        if spatial {
            let output = outputInfo.map {
                "TrueHD Atmos · " + $0.layout + " APAC · " + NuvioAudioInformation.sampleRate(Double($0.sampleRate))
            } ?? "TrueHD Atmos · preparing"
            let targetRate = outputInfo.map {
                NuvioAudioInformation.bitrate(Double($0.targetBitrate)) + " target · lossy APAC"
            } ?? "Preparing encoder"
            let buffered = String(format: "%.1f s rendered · %.1f s read-ahead",
                spatialSession?.queuedSeconds ?? 0, spatialSession?.compressedSeconds ?? 0)
            let clockDelta: String?
            if let session = spatialSession, session.running, let delta = session.clockDeltaMs {
                clockDelta = String(format: "%+.0f ms (estimated)", delta)
            } else { clockDelta = nil }
            return (source, output, [
                "Source  " + source,
                "Track   " + (track.isEmpty ? "Matched TrueHD track" : track),
                "Source bitrate  " + sourceBitrateText,
                "Output  " + (outputInfo.map { "\($0.layout) APAC · \($0.channels) ch · " + NuvioAudioInformation.sampleRate(Double($0.sampleRate)) } ?? "Preparing"),
                "Encoding  " + targetRate,
                "Status  " + spatialOutputStatus,
                "Buffers  " + buffered,
                "Recoveries  " + String(spatialSession?.refillCount ?? 0) + " in current timeline",
                "Last seek  " + (spatialSession?.lastSeekInfo ?? "—"),
                "Clock delta  " + (clockDelta ?? "Not measuring")
            ])
        }
        let driver = nonempty(values["Audio driver"]) ?? "Not reported"
        let format = nonempty(values["Audio format"]) ?? "Not reported"
        let layout = nonempty(values["Audio out"], values["Audio out raw"]) ?? "Layout not reported"
        let sample = NuvioAudioInformation.sampleRate(Double(values["Audio rate"] ?? ""))
        let output = nativeDolbyRequested ?
            (nativeDolbyVerified ? "Native Dolby Digital Plus · negotiated" : "Native Dolby Digital Plus · checking") :
            "Decoded PCM · " + layout + " · " + sample
        let status = nativeDolbyRequested ?
            (nativeDolbyVerified ? "DD+ transport verified; Atmos depends on track" : "Checking native transport") :
            (spatialLastFailure.map { "TrueHD fallback: " + $0 } ?? "Decoded PCM")
        return (source, output, [
            "Source  " + source,
            "Track   " + (track.isEmpty ? "Not reported" : track),
            "Source bitrate  " + sourceBitrateText,
            "Output  " + output,
            "Output layout  " + layout + " · " + sample,
            "Driver  " + driver + " · " + format,
            "Status  " + status,
            "PCM effects  " + (audioEffectsProtected ? "Bypassed" : (activeAudioFilter.isEmpty ? "Off" : "Active"))
        ])
    }

    private func pictureInformationRows(_ page: NuvioMediaInfoPage,
                                        values: [String: String]) -> [String] {
        typealias P = NuvioPictureInformation
        guard let core else { return ["Reading picture properties…"] }
        func value(_ key: String) -> String { P.known(values[key]) ?? "Not reported" }
        func dimensions(_ w: String, _ h: String) -> String { P.dimensions(values[w], values[h]) }
        let submitted = NuvioFrameTapVideoInfo()
        let submittedSize = P.dimensions(submitted["width"], submitted["height"])
        let pixel = P.known(values["Hardware pixel format"]) ?? P.known(values["Decoded pixel format"])
        let reportedProfile = Int(values["Dolby Vision"] ?? "") ?? Int(core.doviProfile)
        let profile = reportedProfile > 0 ? reportedProfile : Int(originalDolbyVisionProfile)
        let isDV = profile > 0 || requiresNativeDolbyVision
        let gamma = (values["HDR transfer"] ?? "").lowercased()
        let isHLG = gamma.contains("arib") || gamma.contains("hlg")
        let isPQ = gamma.contains("smpte2084") || gamma.contains("pq")
        let hdrSource: String
        if isDV { hdrSource = "Dolby Vision" }
        else if isHLG { hdrSource = "HLG" }
        else if isPQ { hdrSource = "HDR10 / PQ" }
        else if sourceColorMetadataReady && sourceIsHDR { hdrSource = "HDR · transfer unknown" }
        else if P.known(values["HDR transfer"]) != nil && sourceColorMetadataReady {
            hdrSource = sourceIsHDR ? "HDR" : "SDR"
        } else { hdrSource = "Not reported" }

        switch page {
        case .pictureFormat:
            let rawAspect = P.positive(values["Aspect"]).map { String(format: "%.2f:1", $0) }
            let aspect = P.known(values["Aspect name"]) ?? rawAspect ?? "Aspect not reported"
            let decodedSize = dimensions("Width", "Height")
            let filteredSize = dimensions("Filtered width", "Filtered height")
            let bitrate = P.positive(values["Video bitrate"]).map { String(format: "%.2f Mbps · estimated", $0 / 1_000_000) } ?? "Not reported"
            return [
                "Codec   " + value("Video codec") + " · " + value("Video format"),
                "Decoded size   " + decodedSize,
                "Cadence   " + P.fps(values["Frame rate"]) + " · " + aspect,
                "Decoded format   " + P.pixelLayout(pixel),
                "Decoder   " + P.decoder(values["Hardware decoder"]),
                "Video bitrate   " + bitrate,
                "After MPV filters   " + filteredSize,
                "Submitted frame   " + submittedSize + (submitted.isEmpty ? "" : " · " + P.pixelLayout(submitted["format"]))
            ]
        case .pictureColor:
            let dvLevel = Int(values["DV level"] ?? "") ?? Int(core.doviLevel)
            let range = P.colorTag(values["Color range"])
            let hdrMetadata = isPQ || isDV || isHLG || (sourceColorMetadataReady && sourceIsHDR)
            let masteringMax = P.nits(values["Mastering max"])
            let masteringMin = P.nits(values["Mastering min"], allowZero: masteringMax != "Not reported")
            let mastering = hdrMetadata ? (masteringMax == "Not reported" ? "Not reported" : masteringMin + " – " + masteringMax) : "Not applicable"
            let light = hdrMetadata ? P.nits(values["MaxCLL"]) + " / " + P.nits(values["MaxFALL"]) : "Not applicable"
            let dvSource = profile > 0 ? "Profile \(profile)" + (dvLevel > 0 ? " · level \(dvLevel)" : "") : (isDV ? "Profile unreported" : "Not applicable")
            return [
                "Source range   " + hdrSource,
                "Primaries / matrix   " + P.colorTag(values["HDR primaries"]) + " / " + P.colorTag(values["Color matrix"]),
                "Transfer   " + P.transfer(values["HDR transfer"]),
                "Signal range   " + range + " · chroma " + value("Chroma location"),
                "Mastering min / max   " + mastering,
                "MaxCLL / MaxFALL   " + light,
                "DV source   " + dvSource,
                "DV layer   " + P.dvLayerStatus(profile: profile, conversionMode: core.getDvConversionMode())
            ]
        case .picturePlayback:
            let drop = P.known(values["Render drops"]) ?? "—"
            let decodeDrop = P.known(values["Decoder drops"]) ?? "—"
            let colorState: String
            if pictureFiltersBlockedByDolbyVision { colorState = "Native DV protected" }
            else if colorFilterInFlight { colorState = "Configuring" }
            else if colorFilterActive { colorState = colorFilterVerified ? "Active" : "Requested" }
            else { colorState = "Off" }
            let clarityState = clarityAvailable ? NuvioPictureStatus() : (isDV ? "Bypassed · DV protected" : (sourceIsHDR ? "Bypassed · HDR protected" : "Unavailable"))
            let dvPath: String
            if profile == 7 {
                let converted = core.getDvConversionMode() == "auto" || core.getDvConversionMode() == "dv81"
                dvPath = converted ? "P7 → P8.1 · RPU converted, no FEL" : "P7 → HDR base · no full FEL"
            } else if isDV { dvPath = "Native single-layer path" }
            else { dvPath = "Not applicable" }
            return [
                "Display   " + core.nativeDisplayRequestDescription,
                "DV request   " + core.nativeDVRequestDescription,
                "DV decode path   " + dvPath,
                "Renderer   " + value("Video output") + " · " + P.fps(values["Estimated FPS"]),
                "Dropped frames   " + drop + " render / " + decodeDrop + " decode",
                "Clarity   " + clarityState,
                "Color processing   " + colorState,
                "Geometry   \(Int((zoom * 100).rounded()))% zoom · \(Int((horizontalStretch * 100).rounded()))% H / \(Int((verticalStretch * 100).rounded()))% V"
            ]
        default:
            return []
        }
    }

    private func updateMediaInfoRows() {
        guard !infoVideoRows.isEmpty else {
            infoRows = ["Reading file properties…"]
            return
        }
        if infoPage.isPicture {
            infoRows = pictureInformationRows(infoPage, values: infoValues)
        } else {
            let audio = mediaAudioLines(values: infoValues)
            if infoPage == .audio { infoRows = audio.details }
            else {
                infoRows = infoVideoRows + ["Audio   " + audio.source, "Output  " + audio.output,
                                            "Bitrate " + infoVideoBitrate]
            }
        }
    }

    private func loadMediaInfo(request: Int) {
        guard let core else { return }
        guard !infoLoadInFlight else { return }
        let mode = mediaAudioModeKey
        infoLoadedMode = mode
        infoLoadInFlight = true
        infoLastPropertyPoll = ProcessInfo.processInfo.systemUptime
        infoLoadSerial += 1
        let serial = infoLoadSerial
        let keys: [(String, String)] = [
            ("Video codec", "video-codec"),
            ("Video format", "video-format"),
            ("Width", "video-params/w"),
            ("Height", "video-params/h"),
            ("Frame rate", "container-fps"),
            ("Audio codec", "audio-codec-name"),
            ("Audio codec short", "current-tracks/audio/codec"),
            ("Audio in", "audio-params/hr-channels"),
            ("Audio in raw", "audio-params/channels"),
            ("Audio source rate", "audio-params/samplerate"),
            ("Audio track", "current-tracks/audio/title"),
            ("Audio language", "current-tracks/audio/lang"),
            ("Audio bitrate", "current-tracks/audio/demux-bitrate"),
            ("Audio out", "audio-out-params/hr-channels"),
            ("Audio out raw", "audio-out-params/channels"),
            ("Audio rate", "audio-out-params/samplerate"),
            ("Audio driver", "current-ao"),
            ("Audio format", "audio-out-params/format"),
            ("Dolby Vision", "current-tracks/video/dolby-vision-profile"),
            ("HDR transfer", "video-params/gamma"),
            ("HDR primaries", "video-params/primaries"),
            ("Video bitrate", "video-bitrate"),
            ("Hardware decoder", "hwdec-current"),
            ("Hardware pixel format", "video-params/hw-pixelformat"),
            ("Decoded pixel format", "video-params/pixelformat"),
            ("Aspect", "video-params/aspect"),
            ("Aspect name", "video-params/aspect-name"),
            ("Filtered width", "video-out-params/w"),
            ("Filtered height", "video-out-params/h"),
            ("Color matrix", "video-params/colormatrix"),
            ("Color range", "video-params/colorlevels"),
            ("Chroma location", "video-params/chroma-location"),
            ("Mastering min", "video-params/min-luma"),
            ("Mastering max", "video-params/max-luma"),
            ("MaxCLL", "video-params/max-cll"),
            ("MaxFALL", "video-params/max-fall"),
            ("DV level", "current-tracks/video/dolby-vision-level"),
            ("Video output", "current-vo"),
            ("Estimated FPS", "estimated-vf-fps"),
            ("Render drops", "frame-drop-count"),
            ("Decoder drops", "decoder-frame-drop-count")
        ]
        var values = [String: String]()
        let group = DispatchGroup()
        for (label, property) in keys {
            group.enter()
            core.getPropertyAsync(property) { result in
                if case .success(let value) = result, let value {
                    values[label] = value
                }
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self, weak core] in
            guard let self, let core, self.core === core,
                  self.trackRefreshID == request, self.toolPanel == .info,
                  self.infoLoadSerial == serial else { return }
            self.infoLoadInFlight = false
            guard self.mediaAudioModeKey == mode, self.infoLoadedMode == mode else { return }
            let width = values["Width"] ?? "?"
            let height = values["Height"] ?? "?"
            let fps = Double(values["Frame rate"] ?? "").map { String(format: "%.3f fps", $0) } ?? "Unknown"
            // mpv's DV profile and gamma describe the SOURCE video, so
            // those values cannot tell whether the user has disabled DV HDMI
            // output on this same file. Report the selected output separately
            // while retaining the original profile for truthful provenance.
            let reportedProfile = Int(values["Dolby Vision"] ?? "") ?? Int(core.doviProfile)
            let dvProfile = reportedProfile > 0
                ? reportedProfile : Int(self.originalDolbyVisionProfile)
            let isDVSource = dvProfile > 0 || self.originalIsDolbyVision
            let convertedP7 = core.getDvConversionMode() == "auto" || core.getDvConversionMode() == "dv81"
            let profileName = dvProfile == 7
                ? (convertedP7 ? "Profile 7 → 8.1" : "Profile 7 · HDR base")
                : (dvProfile > 0 ? "Profile \(dvProfile)" : "DV source")
            let dvOutputSelected = isDVSource && self.dolbyVisionOutputEnabled
                && core.hdrEnabled
            let dv: String
            if !isDVSource {
                dv = "No"
            } else if self.pendingDolbyVisionOutputRestore && core.hdrEnabled {
                dv = "Restoring · " + profileName
            } else {
                dv = dvOutputSelected
                    ? "ON · " + profileName
                    : "OFF · source " + profileName
            }
            let gamma = (values["HDR transfer"] ?? "").lowercased()
            let primaries = (values["HDR primaries"] ?? "").lowercased()
            let hdr: String
            if !core.hdrEnabled {
                hdr = "SDR (requested)"
            } else if isDVSource && self.pendingDolbyVisionOutputRestore {
                hdr = "Dolby Vision (restoring)"
            } else if dvOutputSelected {
                hdr = gamma.contains("arib") || gamma.contains("hlg")
                    ? "HLG (Dolby Vision)" : "Dolby Vision (requested)"
            } else if gamma.contains("arib") || gamma.contains("hlg") {
                hdr = "HLG" + (primaries.contains("2020") ? " · BT.2020" : "")
            } else if isDVSource {
                // tvOS requests the compatible HDR base layer through
                // AVDisplayManager. Profile 5 lacks a normal HDR10 base;
                // distinguish the request from a confirmed TV output mode.
                hdr = dvProfile == 5
                    ? "HDR fallback requested (P5)"
                    : "HDR10 / PQ (requested)"
            } else if gamma.contains("smpte2084") || gamma.contains("pq") {
                hdr = "HDR10 / PQ"
            } else if self.sourceColorMetadataReady && self.sourceIsHDR {
                hdr = "HDR (transfer unknown)"
            } else {
                hdr = gamma.isEmpty ? "Unknown" : "SDR"
            }
            let bitrate: String
            if let bps = Double(values["Video bitrate"] ?? ""),
               bps.isFinite, bps > 0 {
                bitrate = String(format: "%.2f Mbps", bps / 1_000_000)
            } else {
                bitrate = "Unknown"
            }
            self.infoVideoRows = [
                "Video   " + (values["Video codec"] ?? "Unknown") + " · " + (values["Video format"] ?? "Unknown"),
                "Size    " + width + " × " + height,
                "Rate    " + fps,
                "DV      " + dv,
                "HDR     " + hdr
            ]
            self.infoVideoBitrate = bitrate
            self.infoValues = values
            self.updateMediaInfoRows()
            self.renderTrackPanel()
        }
    }


    private func togglePlayback() {
        guard let core else { return }
        explicitChromeHidden = false
        if spatialHolding {
            spatialResumeAfterHold.toggle()
            audioSettingsMessage = spatialResumeAfterHold
                ? "Spatial audio preparing · will resume when ready"
                : "Spatial audio preparing · will stay paused"
            refreshAudioSettingsRows()
            showPanel()
            return
        }
        if waitingForFirstFrame {
            // Deliberate user override for sources that never report a frame.
            waitingForFirstFrame = false
            firstFrameTimeout?.cancel()
            PlayerStartupDiagnostics.mark("mpv-manual-unpause")
            core.setProperty("pause", value: "no")
            playing = true
            showPanel()
            return
        }
        playing.toggle()
        core.setProperty("pause", value: playing ? "no" : "yes")
        showPanel()
    }

    /// Navigate the actual white cache indicators, not a hypothetical
    /// 12-second grid. This is the same list painted by CachedTimelineOverlay.
    /// The list may contain gaps or out-of-order entries because disk writes
    /// and background thumbnail generation complete asynchronously.
    private func adjacentCachedWhiteMark(from seconds: Double,
                                         direction: Int) -> Double? {
        guard seconds.isFinite else { return nil }
        let validSlots = cachedTimeline.frameSlots.filter { slot in
            slot >= 0 && (totalSeconds <= 0 || Double(slot) <= totalSeconds)
        }
        if direction > 0 {
            return validSlots.filter { Double($0) > seconds + 0.001 }
                .min().map(Double.init)
        } else if direction < 0 {
            return validSlots.filter { Double($0) < seconds - 0.001 }
                .max().map(Double.init)
        }
        return nil
    }

    private func stepSeek(_ direction: Int, commitAfterIdle: Bool) {
        guard core != nil else { return }
        let base = targetSeconds ?? max(0, currentSeconds)
        // Native on-demand previews must work before any cached marker
        // exists. Keep the established Apple TV 15-second remote step and
        // let Rust decode the requested uncached keyframe, as on mpvRx.
        let proposed = max(0, base + Double(direction) * 15.0)
        targetSeconds = totalSeconds > 0 ? min(proposed, totalSeconds) : proposed
        scheduleFrames()
        refreshLabels()
        showPanel()
        seekCommitTimer?.invalidate()
        seekCommitTimer = nil
        if commitAfterIdle {
            seekCommitTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
                self?.commitSeek()
            }
        }
    }

    private func commitSeek(resumeAfter: Bool = false,
                            retainPreview: Bool = false,
                            closeChrome: Bool = false) {
        stopPreviewArrowHold()
        seekCommitTimer?.invalidate()
        seekCommitTimer = nil
        guard let seconds = targetSeconds, let seekCore = core else { return }
        if resumeAfter && spatialHolding { spatialResumeAfterHold = true }
        invalidateSpatialWarmSeek()
        deferSpatialPreparationForSeek()
        holdSpatialForCommittedSeek(seekCore, resume: resumeAfter)

        currentSeconds = seconds
        committedSeekTarget = seconds
        committedSeekDate = Date()
        targetSeconds = nil
        circularSeekActive = false
        panStartedWhilePlaying = false
        seekCommitOperationID += 1
        let operation = seekCommitOperationID

        // Stop independent FFmpeg reads before making the main hardware
        // decoder seek. tvOS was sometimes terminating during overlapping
        // touchpad-preview decode and mpv seek/display recovery.
        thumbTimer?.invalidate()
        thumbTimer = nil
        thumbs.cancel()
        if retainPreview && frameViews.first?.image != nil {
            // Keep only the already decoded still briefly while the main
            // player lands at the target. Do not decode more background frames.
            previewHideTimer?.invalidate()
            previewHideTimer = Timer.scheduledTimer(withTimeInterval: 1.1,
                repeats: false) { [weak self] _ in
                self?.stopShowingThumbnail(restoreMain: false)
            }
        } else {
            stopShowingThumbnail(restoreMain: false)
        }
        if frozenVideo.image != nil && !frozenVideo.isHidden {
            mainFramePreviewRestoreTarget = seconds
            mainFramePreviewResumeAfterRestore = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
                guard let self, self.mainFramePreviewRestoreTarget == seconds else { return }
                self.finishNativePreviewRestore()
            }
        }
        if retainPreview {
            PlayerStartupDiagnostics.mark("touchpad-seek-commit")
        }
        if closeChrome {
            // Hide before async seek callbacks: they must not reopen controls.
            explicitChromeHidden = true
            toolbarFocused = false
            toolPanel = .none
            picturePanel.isHidden = true
            trackPanel.isHidden = true
            hideTimer?.invalidate()
        }
        showPanel()

        // Never overlap an FFmpeg thumbnail decode with the main mpv seek.
        // The previous fixed 180ms grace period was insufficient for 4K
        // HEVC, which can keep CPU and decoder buffers busy for seconds.
        // Serial cancellation also releases the thumbnail demux/codec RAM.
        thumbs.cancelAndDrain { [weak self, weak seekCore] in
            guard let self, let seekCore, self.core === seekCore,
                  operation == self.seekCommitOperationID else { return }
            let seekMode = self.spatialPhase == .off ? "absolute" : "absolute+exact"
            self.warmSpatialSeek(at: seconds)
            seekCore.commandAsync(["seek", String(format: "%.3f", seconds), seekMode]) {
                [weak self, weak seekCore] result in
                guard let self, let seekCore, self.core === seekCore,
                      operation == self.seekCommitOperationID else { return }
                if case .failure = result {
                    self.statusLabel.text = "Seek failed; playback can continue"
                }
                // An acknowledged mpv seek is not an unfinished
                // thumbnail operation; don't leave a false crash marker.
                PlayerStartupDiagnostics.clear()
                if resumeAfter {
                    if self.spatialHolding && self.spatialPhase != .off {
                        // The spatial preparation will resume both clocks
                        // after the lightweight seek pre-roll is ready.
                        self.spatialResumeAfterHold = true
                    } else {
                        seekCore.setProperty("pause", value: "no")
                        self.playing = true
                        self.showPanel()
                    }
                }
            }
        }
    }

    private func scheduleFrames() {
        guard let seconds = targetSeconds else { return }
        invalidateSpatialWarmSeek()
        deferSpatialPreparationForSeek()
        explicitChromeHidden = false
        previewIsVisible = true
        filmStrip.alpha = 1
        previewLoadingLabel.isHidden = true
        seekTimeRow.alpha = 1
        previewHideTimer?.invalidate()
        previewHideTimer = nil
        // Preserve the last successfully generated image across distant seeks.
        // The new image replaces it as soon as the cached lookup or decode finishes.

        // Match mpvRx: request the indexed keyframe at or before the actual
        // selected position. The visible window and remote step size stay unchanged.
        let slot = max(0, Int(seconds.rounded()))
        // Only uncached positions need an animated loading indicator.
        // Keep displaying the last good thumbnail underneath meanwhile.
        if thumbs.hasCachedFrame(second: slot) {
            seekPreviewSpinner.stopAnimating()
        } else {
            seekPreviewSpinner.startAnimating()
        }
        if lastCacheLookupBucket != slot {
            // Supersede obsolete work even if the next position is cached.
            thumbs.cancelObsolete(second: slot)
            lastPreviewRequestedBucket = nil
            lastCacheLookupBucket = slot
            if let hot = thumbs.cachedImage(second: slot) {
                frameViews.first?.image = hot
                lastPreviewImageSecond = slot
                seekPreviewSpinner.stopAnimating()
            } else {
                let serial = currentPreviewSerial
                thumbs.lookupCached(second: slot) { [weak self] image, foundSlot, exact in
                    guard let self, self.previewIsVisible,
                          self.currentPreviewSerial == serial,
                          let target = self.targetSeconds,
                          max(0, Int(target.rounded())) == slot,
                          self.link != nil else { return }
                    // A nearby image is NOT the requested timestamp.
                    // Keep the last displayed image rather than presenting
                    // a different cached slot as the new seek position.
                    if exact, let image, let foundSlot {
                        self.frameViews.first?.image = image
                        self.lastPreviewImageSecond = foundSlot
                        self.seekPreviewSpinner.stopAnimating()
                    }
                }
            }
        }

        // One UI coalescing timer; Rust's worker independently fetches and
        // decodes the newest position. Avoid the old 120-200ms UI throttle
        // plus another native 80ms debounce. No background frame generation.
        guard thumbTimer == nil else { return }
        let serial = currentPreviewSerial
        // Profile 5 still uses the main hardware decoder: retain the old
        // conservative path and its cadence rather than flooding playback.
        let profile5 = (core?.doviProfile ?? 0) == 5
        // Android dispatches the first request immediately, then coalesces
        // subsequent moves into an 80ms latest-target cadence. Do not insert
        // an initial 80ms penalty on tvOS.
        let elapsed = Date().timeIntervalSince(lastLiveTouchpadRequest)
        let interval: TimeInterval = profile5
            ? (touchpadPreviewMode && !isTouchScrubbing ? 0.20 : 0.12)
            : max(0, 0.08 - elapsed)
        if !profile5 && interval <= 0 {
            lastLiveTouchpadRequest = Date()
            loadFrames(serial: serial)
            return
        }
        let timer = Timer(timeInterval: interval, repeats: false) {
            [weak self] _ in
            guard let self else { return }
            self.thumbTimer = nil
            self.lastLiveTouchpadRequest = Date()
            self.loadFrames(serial: serial)
        }
        thumbTimer = timer
        // scheduledTimer uses the default runloop mode; during a touchpad
        // tracking gesture it may stop firing. Common modes keep previews
        // requesting while the finger is moving.
        RunLoop.main.add(timer, forMode: .common)
    }

    private func loadFrames(serial: Int) {
        guard previewIsVisible, let link, let targetSeconds,
              serial == currentPreviewSerial else { return }
        let slot = max(0, Int(targetSeconds.rounded()))
        if let cached = thumbs.cachedImage(second: slot) {
            frameViews.first?.image = cached
            lastPreviewImageSecond = slot
            lastPreviewRequestedBucket = slot
            seekPreviewSpinner.stopAnimating()
            return
        }
        // An exact RAM hit is loaded by scheduleFrames.
        // Neighbouring timestamps do not satisfy this requested position.
        if thumbs.hasCachedFrame(second: slot) { return }
        guard lastPreviewRequestedBucket != slot else { return }
        lastPreviewRequestedBucket = slot
        // A playlist cannot have the MP4/MKV byte-range keyframe index that
        // the Rust on-demand engine expects. Browser handoffs may also carry
        // signed MP4 URLs for CDNs that reject independent HTTP Range reads.
        // Keep Rust for supported files; otherwise use mpv's existing decoded
        // video frame while paused, with the established freeze/restore flow.
        let playlist = ["m3u8", "mpd"].contains(link.url.pathExtension.lowercased())
        let profile5 = core?.doviProfile == 5
        if profile5 || playlist || preferNativePreviewForUnindexedSource {
            // Never seek the main movie for thumbnail generation while it
            // is playing. If native capture is unsupported, allow the usual
            // independent decoder as a fallback for non-P5 video.
            if core?.isPaused == true && !mainFramePreviewUnsupported {
                requestNativePreviewTarget(slot, serial: serial)
                return
            }
            if profile5 {
                seekPreviewSpinner.stopAnimating()
                return
            }
        }
        thumbs.request(url: link.url, second: slot) { [weak self] image in
            guard let self, self.previewIsVisible,
                  self.currentPreviewSerial == serial,
                  self.link?.url == link.url,
                  let current = self.targetSeconds,
                  max(0, Int(current.rounded())) == slot else { return }
            if let image {
                self.frameViews.first?.image = image
                self.lastPreviewImageSecond = slot
                self.filmStrip.alpha = 1
                self.seekPreviewSpinner.stopAnimating()
            } else {
                // Both the Rust indexer and independent FFmpeg decoder failed.
                // The URL can still be playable in mpv (e.g. a CDN denying
                // Range/HEAD access). Reuse its active decoder while paused.
                self.lastPreviewRequestedBucket = nil
                if self.core?.isPaused == true &&
                   !self.mainFramePreviewUnsupported {
                    self.preferNativePreviewForUnindexedSource = true
                    self.seekPreviewSpinner.startAnimating()
                    self.requestNativePreviewTarget(slot, serial: serial)
                } else {
                    self.seekPreviewSpinner.stopAnimating()
                }
            }
            self.previewLoadingLabel.isHidden = true
        }
    }

    // MARK: - Native mpv single-decoder preview fallback
    //
    // AVFoundation cannot read MKV reliably. Rather than create the second
    // FFmpeg decoder that repeatedly crashed tvOS, use mpv's own screenshot
    // command on the EXISTING decoder. The original frame is frozen above
    // the movie while paused mpv seeks to candidate frames.
    private func takeMpvStill(allowSoftwareFallback: Bool = true,
                              _ completion: @escaping (UIImage?) -> Void) {
        guard let previewCore = core else { completion(nil); return }
        // This native player renders into AVSampleBufferDisplayLayer, not
        // vo=gpu-next. The normal mpv screenshot command often cannot read
        // that output. Apple's renderer provides the actual displayed
        // CVPixelBuffer; capture it without another demuxer or video decoder.
        if #available(tvOS 17.4, *),
           let buffer = previewCore.videoLayer?.sampleBufferRenderer.displayedPixelBuffer() {
            let context = thumbnailImageContext
            let isHDRPreview = sourceIsHDR || requiresNativeDolbyVision
            DispatchQueue.global(qos: .utility).async {
                let frame = CIImage(cvPixelBuffer: buffer)
                let longer = max(frame.extent.width, frame.extent.height)
                guard longer > 0 else {
                    DispatchQueue.main.async { [weak self] in
                        if allowSoftwareFallback { self?.takeMpvSoftwareStill(completion) }
                        else { completion(nil) }
                    }
                    return
                }
                let scale = min(1, 720.0 / longer)
                var reduced = frame.transformed(by: CGAffineTransform(
                    scaleX: scale, y: scale))
                // Tone-map the tiny screenshot copy into a real SDR output.
                // Neither the source CVPixelBuffer nor displayed DV frame
                // is changed; this work runs off the playback thread.
                if isHDRPreview, let tone = CIFilter(name: "CIToneMapHeadroom"),
                   tone.inputKeys.contains("inputTargetHeadroom") {
                    tone.setValue(reduced, forKey: kCIInputImageKey)
                    tone.setValue(8.0, forKey: "inputSourceHeadroom")
                    tone.setValue(1.0, forKey: "inputTargetHeadroom")
                    if let result = tone.outputImage { reduced = result }
                }
                let image: UIImage?
                let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
                if let cg = context.createCGImage(reduced, from: reduced.extent,
                                                  format: .RGBA8, colorSpace: srgb) {
                    image = UIImage(cgImage: cg)
                } else {
                    image = nil
                }
                DispatchQueue.main.async { [weak self] in
                    if let image {
                        completion(image)
                    } else {
                        // Some 10-bit/DV pixel buffers cannot be converted by
                        // CIImage on all tvOS models. Do not abandon a valid
                        // movie: try mpv's software framebuffer conversion.
                        if allowSoftwareFallback { self?.takeMpvSoftwareStill(completion) }
                        else { completion(nil) }
                    }
                }
            }
            return
        }

        if allowSoftwareFallback {
            PlayerStartupDiagnostics.mark("displayed-pixel-buffer-unavailable")
            takeMpvSoftwareStill(completion)
        } else {
            // Periodic caching must not trigger expensive software screenshots
            // or a 4K CPU copy when HDR/DV uses an inaccessible video layer.
            completion(nil)
        }
    }

    // A second capture route, NOT a second video decoder. mpv converts a
    // frame from the same codec instance when a displayed pixel buffer is
    // unavailable (for example, certain HDR hardware presentation modes).
    private func takeMpvSoftwareStill(_ completion: @escaping (UIImage?) -> Void) {
        guard let previewCore = core else { completion(nil); return }
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("nuvio-preview-\(UUID().uuidString).jpg")
        previewCore.commandAsync(["screenshot-to-file", file.path, "video"]) {
            [weak self, weak previewCore] result in
            guard let self, let previewCore, self.core === previewCore else {
                try? FileManager.default.removeItem(at: file)
                return
            }
            DispatchQueue.global(qos: .utility).async {
                var image: UIImage?
                if case .success = result,
                   let source = CGImageSourceCreateWithURL(file as CFURL, nil) {
                    let options: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 720,
                        kCGImageSourceShouldCacheImmediately: false
                    ]
                    if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0,
                        options as CFDictionary) {
                        image = UIImage(cgImage: cgImage)
                    }
                }
                try? FileManager.default.removeItem(at: file)
                DispatchQueue.main.async { completion(image) }
            }
        }
    }

    private func requestNativePreviewTarget(_ second: Int, serial: Int) {
        guard serial == currentPreviewSerial, previewIsVisible, targetSeconds != nil,
              core?.isPaused == true, !mainFramePreviewUnsupported,
              !waitingForFirstFrame, !displayNegotiationPending else {
            seekPreviewSpinner.stopAnimating()
            return
        }
        mainFramePreviewPending = second
        if mainFramePreviewBusy { return }
        if mainFramePreviewOrigin == nil {
            mainFramePreviewBusy = true
            let generation = mainFramePreviewGeneration
            let position = max(0, core?.timePos ?? currentSeconds)
            takeMpvStill { [weak self] image in
                guard let self, generation == self.mainFramePreviewGeneration,
                      self.previewIsVisible, self.targetSeconds != nil else { return }
                guard let image else {
                    // If this AVSampleBuffer VO has no screenshot support,
                    // don't seek the main movie or allow a hidden video jump.
                    self.mainFramePreviewUnsupported = true
                    self.mainFramePreviewBusy = false
                    self.seekPreviewSpinner.stopAnimating()
                    PlayerStartupDiagnostics.mark("native-screenshot-not-supported")
                    return
                }
                self.mainFramePreviewOrigin = position
                self.frozenVideo.image = image
                self.frozenVideo.isHidden = false
                self.mainFramePreviewBusy = false
                self.continueNativePreview()
            }
        } else {
            continueNativePreview()
        }
    }

    private func continueNativePreview() {
        guard !mainFramePreviewBusy, let origin = mainFramePreviewOrigin,
              let desired = mainFramePreviewPending,
              previewIsVisible, targetSeconds != nil, let previewCore = core else { return }
        mainFramePreviewPending = nil
        mainFramePreviewBusy = true
        mainFramePreviewTarget = desired
        let generation = mainFramePreviewGeneration
        if abs((previewCore.timePos) - Double(desired)) <= 1.0 {
            captureNativePreviewTarget(desired, generation: generation)
            return
        }
        mainFramePreviewAwaitingSeek = true
        previewCore.commandAsync(["seek", String(format: "%.3f", Double(desired)),
                                  "absolute"]) { [weak self] result in
            guard let self, generation == self.mainFramePreviewGeneration else { return }
            if case .failure = result {
                self.mainFramePreviewAwaitingSeek = false
                self.mainFramePreviewBusy = false
                self.mainFramePreviewPending = nil
                self.abortNativePreviewToOrigin(origin)
            }
        }
        // Network streams may never emit playback-restart for a broken seek.
        // Do not leave the frame-capture state or frozen overlay stuck.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            guard let self, generation == self.mainFramePreviewGeneration,
                  self.mainFramePreviewAwaitingSeek,
                  self.mainFramePreviewTarget == desired else { return }
            self.mainFramePreviewAwaitingSeek = false
            let measured = self.core?.timePos ?? -999
            if abs(measured - Double(desired)) <= 5 {
                self.captureNativePreviewTarget(desired, generation: generation)
            } else {
                self.mainFramePreviewBusy = false
                self.abortNativePreviewToOrigin(origin)
            }
        }
    }

    private func captureNativePreviewTarget(_ desired: Int, generation: Int) {
        guard generation == mainFramePreviewGeneration,
              mainFramePreviewBusy, previewIsVisible, let link else { return }
        mainFramePreviewAwaitingSeek = false
        takeMpvStill { [weak self] image in
            guard let self, generation == self.mainFramePreviewGeneration,
                  self.previewIsVisible else { return }
            if let image {
                self.thumbs.cachePlaybackFrame(
                    image, second: desired, automatic: false)
                let selected = max(0, Int((self.targetSeconds ?? -1).rounded()))
                if selected == desired {
                    self.frameViews.first?.image = image
                    self.lastPreviewImageSecond = desired
                    self.filmStrip.alpha = 1
                    self.seekPreviewSpinner.stopAnimating()
                }
                PlayerStartupDiagnostics.mark("native-preview-frame-ready")
            } else {
                self.mainFramePreviewUnsupported = true
                self.seekPreviewSpinner.stopAnimating()
                PlayerStartupDiagnostics.mark("native-preview-capture-unavailable")
            }
            self.mainFramePreviewBusy = false
            self.mainFramePreviewTarget = nil
            if self.mainFramePreviewUnsupported {
                if let original = self.mainFramePreviewOrigin {
                    self.abortNativePreviewToOrigin(original)
                }
            } else if self.link?.url == link.url {
                self.continueNativePreview()
            }
        }
    }

    private func abortNativePreviewToOrigin(_ origin: Double) {
        // Missing snapshot / seek support should never break normal playback.
        seekPreviewSpinner.stopAnimating()
        mainFramePreviewGeneration += 1
        mainFramePreviewPending = nil
        mainFramePreviewTarget = nil
        mainFramePreviewOrigin = nil
        mainFramePreviewBusy = false
        mainFramePreviewAwaitingSeek = false
        mainFramePreviewRestoreTarget = origin
        core?.commandAsync(["seek", String(format: "%.3f", origin), "absolute"]) {
            [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                guard let self, self.mainFramePreviewRestoreTarget == origin else { return }
                self.finishNativePreviewRestore()
            }
        }
    }

    private func finishNativePreviewRestore() {
        let resume = mainFramePreviewResumeAfterRestore
        mainFramePreviewResumeAfterRestore = false
        mainFramePreviewRestoreTarget = nil
        frozenVideo.isHidden = true
        frozenVideo.image = nil
        if resume {
            if spatialHolding && spatialPhase != .off {
                spatialResumeAfterHold = true
            } else {
                core?.setProperty("pause", value: "no")
                playing = true
                showPanel()
            }
        }
    }

    private func leavePlayback(naturalEnd: Bool = false, returnToCompanion: Bool = true) {
        stopSpatialAudio(message: "", resumeHeld: false)
        stopSpeakerTest(resume: false)
        nativeDolbyOperation += 1
        startupAudioRequest += 1
        nativeDolbyFallbackTrackID = nil
        audioMixRequest += 1
        audioMetadataRequest += 1
        resumeOfferTimeout?.cancel()
        resumeOfferTimeout = nil
        // Take the receipt before clearing the decoder or preview state.
        // Thumbnail scrubs temporarily seek the decoder; never report the
        // uncommitted preview cursor as watched progress.
        let receipt: URL?
        if let session = link?.companionSession, let core {
            let position = mainFramePreviewOrigin ?? mainFramePreviewRestoreTarget ?? core.timePos
            let duration = core.duration > 0 ? core.duration : totalSeconds
            receipt = (position > 2 || naturalEnd)
                ? NuvioCompanionReceipt.receipt(session: session, position: position,
                    duration: duration, finished: naturalEnd) : nil
        } else {
            receipt = nil
        }
        saveHistorySnapshot(finishing: naturalEnd)
        stopPreviewArrowHold()
        NuvioFrameTapStop()
        frameTapInstalled = false
        playbackGeneration += 1
        isPreparingPlayback = false
        waitingForFirstFrame = false
        firstFrameTimeout?.cancel()
        firstFrameTimeout = nil
        subtitleURLToLoad = nil
        subtitleAlreadyRequested = false
        hasSelectedSubtitlesManually = false
        PlayerStartupDiagnostics.clear()
        colorFilterTimer?.invalidate()
        colorFilterTimer = nil
        colorFilterOperation += 1
        mainFramePreviewGeneration += 1
        mainFramePreviewOrigin = nil
        mainFramePreviewPending = nil
        mainFramePreviewRestoreTarget = nil
        mainFramePreviewBusy = false
        mainFramePreviewAwaitingSeek = false
        frozenVideo.isHidden = true
        frozenVideo.image = nil
        thumbs.clear()
        thumbTimer?.invalidate()
        previewHideTimer?.invalidate()
        previewIsVisible = false
        holdActivationTimer?.invalidate()
        holdActivationTimer = nil
        lockedSeekDirection = 0
        lockedSpeedIndex = 0
        resumeAfterLockedSeek = false
        circularSeekActive = false
        panStartedWhilePlaying = false
        touchpadPreviewMode = false
        seekCommitOperationID += 1
        displayNegotiationPending = false
        frameViews.first?.image = nil
        previewLoadingLabel.text = ""
        previewLoadingLabel.isHidden = true
        heldDirection = 0
        holdTickCount = 0
        isTouchScrubbing = false
        repeatTimer?.invalidate()
        repeatTimer = nil
        seekCommitTimer?.invalidate()
        seekCommitTimer = nil
        toolPanel = .none
        toolbarFocused = false
        trackPanel.isHidden = true
        trackRefreshID += 1
        core?.setVisible(false)
        core?.dispose()
        core = nil
        link = nil
        targetSeconds = nil
        committedSeekTarget = nil
        committedSeekDate = nil
        playing = false
        picturePanel.isHidden = true
        statusLabel.isHidden = false
        idleLabel.isHidden = false
        statusLabel.text = "Choose a stream from Nuvio"
        titleLabel.text = ""
        filmStrip.alpha = 0
        seekTimeRow.alpha = 0
        seekPreviewSpinner.stopAnimating()
        showPanel()
        offeredResumePosition = 0
        pendingResumePercent = nil
        resumeButton.isHidden = true
        clearIntroLookup()
        idleLabel.isHidden = true
        statusLabel.isHidden = true
        panel.isHidden = true
        historyHome.reload()
        historyHome.isHidden = false
        // On the Recent gallery, real UIButton cards own Siri Remote focus.
        remote.isHidden = !historyHome.preferredFocusEnvironments.isEmpty
        view.bringSubviewToFront(historyHome)
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
        // A normal exit/EOF returns the one-shot progress receipt to Nuvio.
        // No app switch on Home, backgrounding, or a new incoming stream.
        if returnToCompanion, let receipt {
            UIApplication.shared.open(receipt, options: [:]) { success in
                if !success { NSLog("[NuvioCompanion] Return unavailable; local history retained") }
            }
        }
    }

    private func showPanel() {
        hideTimer?.invalidate()
        if explicitChromeHidden, core != nil {
            controlsVisible = false
            panel.isHidden = true
            progress.isHidden = true
            cachedTimeline.isHidden = true
            playbackPositionMarker.isHidden = true
            cacheRateLabel.isHidden = true
            currentLabel.isHidden = true
            endLabel.isHidden = true
            statusLabel.isHidden = true
            return
        }
        let hasPlayerControls = core != nil && (
            !playing || lockedSeekDirection != 0 ||
            isTouchScrubbing || targetSeconds != nil ||
            toolbarFocused || toolPanel != .none
        )
        // Down focuses the toolbar during active playback. Show the
        // progress bar, cached segments, playhead and timestamps alongside
        // those controls, without pausing playback or opening seek preview.
        // Auto-hide and Back still dismiss the complete playback chrome.
        let showTimeline = core != nil && (!playing ||
            lockedSeekDirection != 0 || isTouchScrubbing || toolbarFocused)
        controlsVisible = hasPlayerControls
        panel.isHidden = !hasPlayerControls
        progress.isHidden = !showTimeline
        // Thumbnail-cache markers are intentionally not displayed.
        // Preserve the underlying slot data for seeking logic only.
        cachedTimeline.isHidden = true
        playbackPositionMarker.isHidden = !showTimeline
        // Video/disk telemetry is a PAUSED-player control only.
        // Never show it during unpaused playback, including when Down,
        // toolbar focus, or an open menu makes controls temporarily visible.
        let showMetrics = core != nil && !playing && hasPlayerControls
        cacheRateLabel.isHidden = !showMetrics
        currentLabel.isHidden = !showTimeline
        endLabel.isHidden = !showTimeline
        statusLabel.isHidden = core != nil && playing && !waitingForFirstFrame
        updateToolbarFocus()
        // No timeout while the FF/RW lock is running or a finger is moving
        // across the touch surface. Only genuine inactivity can hide chrome.
        if hasPlayerControls && lockedSeekDirection == 0 &&
           !previewIsVisible && !isTouchScrubbing &&
           targetSeconds == nil && toolPanel == .none {
            hideTimer = Timer.scheduledTimer(withTimeInterval: 3.0,
                repeats: false) { [weak self] _ in
                guard let self, self.lockedSeekDirection == 0,
                      !self.previewIsVisible, !self.isTouchScrubbing,
                      self.targetSeconds == nil,
                      self.toolPanel == .none else { return }
                self.hidePlaybackChrome()
            }
        }
    }

    @objc private func refreshClock() {
        if resumeButton.isHidden, core != nil,
           !isPreparingPlayback, !waitingForFirstFrame,
           Date().timeIntervalSince(lastHistorySnapshot) >= 5 {
            saveHistorySnapshot()
        }
        if !configuredNativeP5Preview, (core?.doviProfile ?? 0) == 5 {
            configuredNativeP5Preview = true
            thumbs.setNativeDolbyVisionOnly(true)
        }
        // DV profile information can arrive after the first frame, and an
        // experimental filter could temporarily alter output tags. As soon
        // as we ever detect DV in the source, latch it for the full movie
        // and unwind the CPU-copy filter before it can cause sustained lag.
        if !originalIsDolbyVision, (core?.doviProfile ?? 0) > 0 {
            originalIsDolbyVision = true
            originalDolbyVisionProfile = core?.doviProfile ?? 0
            sourceIsDolbyVision = true
            sourceIsHDR = true
            sourceColorMetadataReady = true
            NuvioPictureReset()
            if pictureFiltersBlockedByDolbyVision {
                experimentalHDRColorBoost = false
                vividEnabled = false
                colorEffectRequestedForVideo = false
            }
            scheduleColorFilterUpdate()
            updatePictureLabels()
            NSLog("[NuvioColor] Dolby Vision detected; output protected when enabled")
        }
        totalSeconds = max(0, core?.duration ?? totalSeconds)
        if targetSeconds == nil {
            let actual = max(0, core?.timePos ?? currentSeconds)
            if let pin = committedSeekTarget {
                // Long remote remux seeks can take multiple seconds. Do not
                // let stale mpv time-pos suddenly move the timeline back.
                let aged = Date().timeIntervalSince(committedSeekDate ?? .distantPast) > 12.0
                if abs(actual - pin) <= 3.0 || aged {
                    committedSeekTarget = nil
                    committedSeekDate = nil
                    currentSeconds = actual
                } else {
                    currentSeconds = pin
                }
            } else {
                currentSeconds = actual
            }
        }
        refreshSpatialAudio()
        refreshOpenMediaInformation()
        refreshIntroOffer()
        // Feed the active media timestamp into the renderer's decoded-frame
        // tap. Conversion runs on a private GPU queue and JPEGs write on the
        // existing serial cache writer. Nothing seeks or opens another codec.
        let playbackSecond = core?.timePos ?? -1
        // Refresh the active renderer identity after HDMI mode changes and
        // AVSampleBufferDisplayLayer flushes.  The previous swizzle could
        // monitor a stale renderer and silently receive zero samples.
        if frameTapInstalled, let layer = core?.videoLayer {
            NuvioFrameTapRefreshTargets(layer, layer.sampleBufferRenderer)
        }
        // Capture is tied to the stream's decoded video samples, NEVER to
        // the seek controls, overlay visibility, loading flags or a manually
        // maintained playback flag. Any of those UI flags can remain active
        // while tvOS continues presenting a normally advancing movie.
        // A paused player emits no continuous samples, so this does not
        // spin a decoder, poll a stream or create thumbnails while idle.
        let captureAllowed = frameTapInstalled && core != nil
            && playbackSecond.isFinite && playbackSecond >= 0
        NuvioFrameTapSetPlaybackSecond(captureAllowed
            ? Int64(playbackSecond) : -1)
        refreshLabels()
        // No whole-movie indexing: only user-requested previews and cheap
        // existing playback captures enter the session-local RAM cache.
        // Sample the separate media-cache, sparse range-cache and JPEG disk
        // writers once a second. Only actual writes count toward DISK MB/s.
        if Date().timeIntervalSince(lastCacheUIUpdate) >= 1.0 {
            lastCacheUIUpdate = Date()
            if toolPanel == .picture { updatePictureLabels() }
            // This mpv property is the INPUT/network bytes per second,
            // not the tiny thumbnail JPEG write rate.
            if let playingCore = core {
                let expectedGeneration = playbackGeneration
                playingCore.getPropertyAsync("cache-speed") {
                    [weak self, weak playingCore] result in
                    guard let self, let playingCore,
                          self.core === playingCore,
                          self.playbackGeneration == expectedGeneration else { return }
                    if case .success(let raw) = result,
                       let raw, let bytesPerSecond = Double(raw) {
                        self.videoInputRateMbps = max(0, bytesPerSecond * 8 / 1_000_000)
                    }
                }
                // Temporary compressed media bytes saved in the same mpv
                // disk cache; preview JPEGs remain separate and persistent.
                playingCore.getPropertyAsync("demuxer-cache-state/file-cache-bytes") {
                    [weak self, weak playingCore] result in
                    guard let self, let playingCore,
                          self.core === playingCore,
                          self.playbackGeneration == expectedGeneration else { return }
                    if case .success(let raw) = result,
                       let raw, let bytes = Double(raw), bytes.isFinite {
                        let now = Date()
                        let size = max(0, bytes)
                        // The disk-cache byte count is sampled each second.
                        // Its positive growth gives measured disk fill MB/s,
                        // distinct from network INPUT Mb/s and preview JPEGs.
                        if let previous = self.videoDiskCacheBytes,
                           let previousAt = self.lastVideoDiskCacheSampleAt {
                            let elapsed = now.timeIntervalSince(previousAt)
                            if elapsed > 0.25 {
                                self.videoDiskWriteRateMBps = max(0, size - previous)
                                    / elapsed / 1_000_000
                            }
                        }
                        self.videoDiskCacheBytes = size
                        self.lastVideoDiskCacheSampleAt = now
                    }
                }
            }
            let videoText = videoInputRateMbps.map {
                String(format: "%.1f", $0)
            } ?? "—"
            // The separate native sparse range cache writes compressed
            // network video segments to .range files. Account for those real
            // bytes as well as mpv's (optional) file cache and saved JPEGs.
            let rangeBytes = nuvio_range_written_bytes()
            let sampledAt = Date()
            if let lastBytes = lastRangeCacheBytesWritten,
               let previousAt = lastRangeCacheSampleAt {
                let elapsed = sampledAt.timeIntervalSince(previousAt)
                if elapsed > 0.25 {
                    let growth = rangeBytes >= lastBytes
                        ? rangeBytes - lastBytes : 0
                    rangeCacheWriteRateMBps = Double(growth)
                        / elapsed / 1_000_000
                }
            }
            lastRangeCacheBytesWritten = rangeBytes
            lastRangeCacheSampleAt = sampledAt
            let stats = thumbs.cacheStats()
            let diskRate = max(0, videoDiskWriteRateMBps ?? 0)
                + max(0, stats.writeMBPerSecond)
                + rangeCacheWriteRateMBps
            let diskText = String(format: "%.3f", diskRate)
            cacheRateLabel.text = "VIDEO \(videoText) Mb/s  ·  DISK \(diskText) MB/s"
            // Metrics polling continues for accuracy while the label remains
            // hidden. Prevent a stale visible label after an async resume.
            if playing || explicitChromeHidden || !controlsVisible {
                cacheRateLabel.isHidden = true
            }
            // Keep cached-frame highlighting; omit all capture/decode/debug
            // counters from the user-facing playback overlay.
            // Focus animations can run while the progress overlay is visible.
            // Do not redraw hundreds of timeline notches every second unless
            // actual coverage or duration changed. Set iteration order is
            // unstable, so compare sorted slots for a meaningful difference.
            let newSlots = stats.slots.sorted()
            if cachedTimeline.frameSlots != newSlots ||
               abs(cachedTimeline.durationSeconds - totalSeconds) > 0.5 {
                cachedTimeline.durationSeconds = totalSeconds
                cachedTimeline.frameSlots = newSlots
                // The cache overlay is hidden; no white tick redraw is needed.
            }
        }
    }

    /// Keep the center of the thumbnail above the progress playhead.
    /// The preview stays hidden during ordinary playback, as before, but
    /// its position remains in sync so it appears correctly on pause or
    /// locked/circular seeking without a jump from screen center.
    private func updateThumbnailHorizontalPosition() {
        guard let center = thumbnailCenterXConstraint,
              progress.bounds.width > 1, view.bounds.width > 0 else { return }

        let seconds = targetSeconds ?? currentSeconds
        let fraction: CGFloat
        if totalSeconds > 0, totalSeconds.isFinite, seconds.isFinite {
            fraction = CGFloat(min(1, max(0, seconds / totalSeconds)))
        } else {
            fraction = 0
        }
        // Place the vertical playhead directly on the real progress track,
        // including during thumbnail scrubs. Unlike the large preview image,
        // this narrow indicator does not need endpoint clamping.
        playbackMarkerXConstraint?.constant = progress.bounds.width * fraction
        // Convert points from the actual progress track to controller space.
        // A 0% seek sits at the track's start; 100% at its end.
        let start = progress.convert(CGPoint(x: progress.bounds.minX,
                                             y: progress.bounds.midY), to: view).x
        let end = progress.convert(CGPoint(x: progress.bounds.maxX,
                                           y: progress.bounds.midY), to: view).x
        let timelineX = start + (end - start) * fraction
        // At either extreme the large 604pt preview must not be cut off.
        let margin: CGFloat = 16
        let halfWidth = seekPreviewWidth / 2
        let minimum = halfWidth + margin
        let maximum = max(minimum, view.bounds.width - halfWidth - margin)
        let centeredX = min(maximum, max(minimum, timelineX))
        if abs(center.constant - centeredX) > 0.25 {
            center.constant = centeredX
        }
    }

    private func refreshLabels() {
        let seconds = targetSeconds ?? currentSeconds
        progress.progress = Float(max(0, min(1, totalSeconds > 0 ? seconds / totalSeconds : 0)))
        updateThumbnailHorizontalPosition()
        currentLabel.text = clockString(seconds)
        endLabel.text = totalSeconds > 0 ? clockString(totalSeconds) : "--:--"
        let seekTimestamp = lockedSeekDirection != 0
            ? (lockedSeekDirection > 0 ? "FAST FORWARD" : "REWIND") +
              "  ·  " + ["8×", "20×", "50×", "110×", "240×"][lockedSpeedIndex] +
              "  ·  " + clockString(seconds)
            : clockString(seconds)
        // Gentle translucent text highlight, never a glass BACKGROUND.
        seekTimeLabel.attributedText = NSAttributedString(
            string: seekTimestamp, attributes: [
                .foregroundColor: UIColor.white.withAlphaComponent(0.50),
                .strokeColor: UIColor.white.withAlphaComponent(0.18),
                .strokeWidth: -0.55,
                .kern: 0.05
            ])
    }

    private func clockString(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0:00" }
        let whole = Int(max(0, seconds))
        let hours = whole / 3600, minutes = (whole / 60) % 60, secs = whole % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, secs) }
        return String(format: "%d:%02d", minutes, secs)
    }

    deinit {
        if let audioRouteObserver { NotificationCenter.default.removeObserver(audioRouteObserver) }
        speakerTestPlayer?.stop()
        introLookupTask?.cancel()
        skipIntroOfferTimeout?.cancel()
        clock?.invalidate()
        firstFrameTimeout?.cancel()
        resumeOfferTimeout?.cancel()
        repeatTimer?.invalidate()
        holdActivationTimer?.invalidate()
        thumbTimer?.invalidate()
        seekCommitTimer?.invalidate()
        previewHideTimer?.invalidate()
        hideTimer?.invalidate()
        NuvioFrameTapStop()
        colorFilterTimer?.invalidate()
        core?.dispose()
    }
}
