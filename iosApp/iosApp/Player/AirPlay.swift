import AVFoundation
import AVKit
import UIKit
import ComposeApp

// AirPlay for the mpv player.
//
// mpv draws into a Metal layer, which AirPlay cannot send to a TV on its own, so a TV is reached in
// one of two ways, chosen per stream:
//
// - Native AirPlay: when the AirPlay route is active and the stream is one AirPlay receivers decode
//   (MP4/MOV/HLS with H.264/HEVC video), an AVPlayer takes the stream over and AirPlay hands it to the
//   TV, which fetches and decodes it itself, at full quality. mpv waits paused and picks up where the
//   TV stopped when the route goes away.
// - External display: for everything else, when the screen is mirrored to the TV (Screen Mirroring or
//   a cable), mpv's picture moves to the TV window full screen.
//
// Either way the phone keeps the player controls and works as the remote: the bridge routes playback
// and track calls to the native session while it is active.

/// A stream the player could hand to AirPlay.
struct AirPlaySource {
    let url: URL
    let headers: [String: String]
    /// The container and codecs are ones AirPlay receivers decode themselves.
    let isNativeCompatible: Bool

    private static let nativeContainers = ["mp4", "mov", "hls", "applehttp"]
    private static let nativeVideoCodecs: Set<String> = ["h264", "hevc"]
    private static let nativeAudioCodecs: Set<String> = ["aac", "ac3", "eac3", "mp3", "alac"]

    static func isNativeCompatible(fileFormat: String, videoCodec: String, audioCodec: String) -> Bool {
        let format = fileFormat.lowercased()
        guard nativeContainers.contains(where: { format.contains($0) }) else { return false }
        guard nativeVideoCodecs.contains(videoCodec.lowercased()) else { return false }
        return audioCodec.isEmpty || nativeAudioCodecs.contains(audioCodec.lowercased())
    }
}

// MARK: - Controller

/// Moves the player's video to an AirPlay TV and back. Owned by one full-screen mpv player.
final class AirPlayController: NSObject {
    private unowned let player: MPVPlayerViewController
    /// The native session the TV is playing. Player calls go here while it is set.
    private(set) var session: AirPlayNativeSession?
    /// A native session waiting for the TV to take over.
    private var probe: AirPlayNativeSession?
    private var probeTimeout: DispatchWorkItem?
    /// The stream native AirPlay did not take, so it is not retried until the source or route changes.
    private var rejectedSourceUrl: URL?
    private var hintedSourceUrl: URL?
    private(set) var isVideoOnExternalDisplay = false
    private var isInvalidated = false

    private let overlay = AirPlayPhoneOverlay()
    private let routePicker: AVRoutePickerView = {
        let picker = AVRoutePickerView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        picker.prioritizesVideoDevices = true
        picker.alpha = 0
        picker.isUserInteractionEnabled = false
        return picker
    }()

    private static let probeTimeoutSeconds: TimeInterval = 12

    init(player: MPVPlayerViewController) {
        self.player = player
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(routeChanged),
            name: AVAudioSession.routeChangeNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(routeChanged),
            name: ExternalDisplay.didChange, object: nil
        )
    }

    func install(in view: UIView) {
        overlay.frame = view.bounds
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(overlay)
        view.addSubview(routePicker)
    }

    /// The TV the video is on, or nil while it plays on the phone.
    var deviceName: String? {
        guard session != nil || isVideoOnExternalDisplay else { return nil }
        return Self.airPlayOutput?.portName ?? "TV"
    }

    func showRoutePicker() {
        guard let button = Self.firstButton(in: routePicker) else { return }
        button.sendActions(for: .touchUpInside)
    }

    /// The player is about to open another stream: the current one leaves the TV without resuming locally.
    func sourceWillChange() {
        cancelProbe()
        endSession(resumeLocally: false)
        rejectedSourceUrl = nil
        hintedSourceUrl = nil
        overlay.hideHint()
    }

    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        NotificationCenter.default.removeObserver(self)
        cancelProbe()
        endSession(resumeLocally: false)
        moveVideo(toExternalDisplay: false)
        overlay.removeFromSuperview()
        routePicker.removeFromSuperview()
    }

    @objc private func routeChanged() {
        if Thread.isMainThread { evaluate() } else { DispatchQueue.main.async { [weak self] in self?.evaluate() } }
    }

    /// Re-decides where the video plays. Called when the route, the external display or the stream changes.
    func evaluate() {
        guard !isInvalidated else { return }
        guard player.participatesInAirPlay else {
            cancelProbe()
            endSession(resumeLocally: true)
            moveVideo(toExternalDisplay: false)
            updateOverlay()
            return
        }

        if Self.airPlayOutput == nil {
            cancelProbe()
            endSession(resumeLocally: true)
            rejectedSourceUrl = nil
            hintedSourceUrl = nil
        } else if session == nil, probe == nil, let source = player.airPlaySource, source.url != rejectedSourceUrl {
            if source.isNativeCompatible {
                startProbe(source)
            } else {
                InAppLogBridge.shared.info(tag: "AirPlay", message: "stream format is not one AirPlay TVs decode; native AirPlay skipped")
                rejectedSourceUrl = source.url
            }
        }

        moveVideo(toExternalDisplay: session == nil && ExternalDisplay.shared.videoHost != nil)
        updateOverlay()
    }

    // MARK: Native session

    private func startProbe(_ source: AirPlaySource) {
        InAppLogBridge.shared.info(tag: "AirPlay", message: "offering the stream to the AirPlay TV")
        let candidate = AirPlayNativeSession(source: source)
        probe = candidate
        candidate.onExternalPlaybackChanged = { [weak self, weak candidate] active in
            guard let self, let candidate else { return }
            self.externalPlaybackChanged(candidate, active: active)
        }
        candidate.onFailure = { [weak self, weak candidate] message in
            guard let self, let candidate else { return }
            self.nativeSessionFailed(candidate, message: message)
        }
        candidate.start(atMs: player.positionMs)

        let timeout = DispatchWorkItem { [weak self, weak candidate] in
            guard let self, let candidate, self.probe === candidate else { return }
            // An AirPlay speaker, or a TV that did not take the stream.
            InAppLogBridge.shared.info(tag: "AirPlay", message: "AirPlay route did not take the video; staying on mpv")
            self.cancelProbe()
            self.rejectedSourceUrl = source.url
            self.updateOverlay()
        }
        probeTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.probeTimeoutSeconds, execute: timeout)
    }

    private func externalPlaybackChanged(_ candidate: AirPlayNativeSession, active: Bool) {
        if active, probe === candidate {
            probeTimeout?.cancel()
            probeTimeout = nil
            probe = nil
            session = candidate
            let wasPlaying = player.isPlayerPlaying
            candidate.seek(toMs: player.positionMs)
            candidate.setSpeed(player.currentSpeed)
            candidate.isMuted = false
            if wasPlaying { candidate.play() } else { candidate.pause() }
            player.pausePlayback()
            InAppLogBridge.shared.info(tag: "AirPlay", message: "TV took over playback")
            evaluate()
        } else if !active, session === candidate {
            InAppLogBridge.shared.info(tag: "AirPlay", message: "TV left; resuming on the phone")
            endSession(resumeLocally: true)
            evaluate()
        }
    }

    private func nativeSessionFailed(_ candidate: AirPlayNativeSession, message: String) {
        guard candidate === session || candidate === probe else { return }
        InAppLogBridge.shared.warn(tag: "AirPlay", message: "native AirPlay failed: \(message)")
        rejectedSourceUrl = candidate.sourceUrl
        if candidate === probe {
            cancelProbe()
        } else {
            endSession(resumeLocally: true)
        }
        evaluate()
    }

    private func cancelProbe() {
        probeTimeout?.cancel()
        probeTimeout = nil
        probe?.invalidate()
        probe = nil
    }

    private func endSession(resumeLocally: Bool) {
        guard let current = session else { return }
        session = nil
        let positionMs = current.positionMs
        let wasPlaying = current.isPlaying && !current.isEnded
        current.invalidate()
        guard resumeLocally else { return }
        player.seekToMs(positionMs)
        if wasPlaying { player.playPlayback() }
    }

    // MARK: Phone and TV surfaces

    private func moveVideo(toExternalDisplay: Bool) {
        let host = toExternalDisplay ? ExternalDisplay.shared.videoHost : nil
        ExternalDisplay.shared.setShowsVideo(host != nil)
        guard isVideoOnExternalDisplay != (host != nil) || host !== player.videoSurfaceHost else { return }
        isVideoOnExternalDisplay = host != nil
        player.moveVideoSurface(to: host)
        InAppLogBridge.shared.info(tag: "AirPlay", message: host != nil ? "video moved to the external display" : "video back on the phone")
    }

    private func updateOverlay() {
        overlay.show(deviceName: deviceName)
        guard
            !isInvalidated, player.participatesInAirPlay,
            Self.airPlayOutput != nil, session == nil, probe == nil, !isVideoOnExternalDisplay,
            let rejected = rejectedSourceUrl, rejected != hintedSourceUrl,
            rejected == player.airPlaySource?.url
        else { return }
        hintedSourceUrl = rejected
        overlay.showHint(
            "This video can't be sent to a TV directly. To watch it on a TV, turn on Screen Mirroring in Control Center: Nuvio shows the video full screen there."
        )
    }

    private static var airPlayOutput: AVAudioSessionPortDescription? {
        AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }
    }

    private static func firstButton(in view: UIView) -> UIButton? {
        for subview in view.subviews {
            if let button = subview as? UIButton { return button }
            if let button = firstButton(in: subview) { return button }
        }
        return nil
    }
}

// MARK: - Native session

/// An AVPlayer that only plays through AirPlay: the TV fetches and decodes the stream.
final class AirPlayNativeSession: NSObject {
    let sourceUrl: URL
    var onExternalPlaybackChanged: ((Bool) -> Void)?
    var onFailure: ((String) -> Void)?

    private let avPlayer: AVPlayer
    private let item: AVPlayerItem
    private var observations: [NSKeyValueObservation] = []
    private var pendingSeekMs: Int64?
    private var speed: Float = 1
    private var wantsPlaying = false
    private var audibleGroup: AVMediaSelectionGroup?
    private var legibleGroup: AVMediaSelectionGroup?
    private(set) var isEnded = false
    private(set) var tracksGeneration: Int64 = 0

    init(source: AirPlaySource) {
        sourceUrl = source.url
        var options: [String: Any] = [:]
        if !source.headers.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = source.headers
        }
        let asset = AVURLAsset(url: source.url, options: options)
        item = AVPlayerItem(asset: asset)
        avPlayer = AVPlayer(playerItem: item)
        avPlayer.allowsExternalPlayback = true
        avPlayer.usesExternalPlaybackWhileExternalScreenIsActive = true
        // mpv keeps the sound until the TV takes over.
        avPlayer.isMuted = true
        super.init()

        observations.append(avPlayer.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] player, _ in
            let active = player.isExternalPlaybackActive
            DispatchQueue.main.async { self?.onExternalPlaybackChanged?(active) }
        })
        observations.append(item.observe(\.status, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async { self?.itemStatusChanged(item) }
        })
        NotificationCenter.default.addObserver(
            self, selector: #selector(playedToEnd), name: .AVPlayerItemDidPlayToEndTime, object: item
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(failedToPlayToEnd(_:)), name: .AVPlayerItemFailedToPlayToEndTime, object: item
        )
    }

    func start(atMs positionMs: Int64) {
        seek(toMs: positionMs)
        play()
    }

    func invalidate() {
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        NotificationCenter.default.removeObserver(self)
        onExternalPlaybackChanged = nil
        onFailure = nil
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
    }

    var isMuted: Bool {
        get { avPlayer.isMuted }
        set { avPlayer.isMuted = newValue }
    }

    // MARK: Playback

    func play() {
        wantsPlaying = true
        isEnded = false
        avPlayer.rate = speed
    }

    func pause() {
        wantsPlaying = false
        avPlayer.pause()
    }

    func seek(toMs positionMs: Int64) {
        let target = max(positionMs, 0)
        isEnded = false
        guard item.status == .readyToPlay else {
            pendingSeekMs = target
            return
        }
        pendingSeekMs = nil
        let time = CMTime(value: target, timescale: 1000)
        avPlayer.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func seek(byMs offsetMs: Int64) {
        seek(toMs: positionMs + offsetMs)
    }

    func setSpeed(_ value: Float) {
        speed = value > 0 ? value : 1
        if wantsPlaying { avPlayer.rate = speed }
    }

    var playbackSpeed: Float { speed }
    var isPlaying: Bool { wantsPlaying && avPlayer.timeControlStatus != .paused }
    var isLoading: Bool { item.status != .readyToPlay || avPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate }

    var positionMs: Int64 {
        if let pendingSeekMs { return pendingSeekMs }
        return Self.milliseconds(avPlayer.currentTime())
    }

    var durationMs: Int64 { Self.milliseconds(item.duration) }

    var bufferedMs: Int64 {
        let now = avPlayer.currentTime()
        let range = item.loadedTimeRanges
            .map(\.timeRangeValue)
            .first { $0.containsTime(now) }
        return range.map { Self.milliseconds($0.end) } ?? positionMs
    }

    // MARK: Tracks

    var audioTracks: [TrackInfo] { tracks(in: audibleGroup, type: "audio") }
    var subtitleTracks: [TrackInfo] { tracks(in: legibleGroup, type: "sub") }

    func selectAudio(_ id: Int) { select(id, in: audibleGroup) }
    func selectSubtitle(_ id: Int) { select(id, in: legibleGroup) }

    private func tracks(in group: AVMediaSelectionGroup?, type: String) -> [TrackInfo] {
        guard let group else { return [] }
        let selected = item.currentMediaSelection.selectedMediaOption(in: group)
        return group.options.enumerated().map { index, option in
            TrackInfo(
                index: index,
                id: index + 1,
                type: type,
                title: option.displayName,
                lang: option.extendedLanguageTag ?? option.locale?.identifier ?? "",
                codec: "",
                selected: option == selected
            )
        }
    }

    /// [id] is 1-based, as the bridge reports it; anything outside the options turns the group off.
    private func select(_ id: Int, in group: AVMediaSelectionGroup?) {
        guard let group else { return }
        let option = group.options.indices.contains(id - 1) ? group.options[id - 1] : nil
        if option == nil, !group.allowsEmptySelection { return }
        item.select(option, in: group)
        tracksGeneration &+= 1
    }

    // MARK: Item events

    private func itemStatusChanged(_ item: AVPlayerItem) {
        switch item.status {
        case .readyToPlay:
            if let pendingSeekMs { seek(toMs: pendingSeekMs) }
            loadMediaSelectionGroups()
        case .failed:
            onFailure?(item.error?.localizedDescription ?? "the stream could not be opened")
        default:
            break
        }
    }

    private func loadMediaSelectionGroups() {
        let asset = item.asset
        Task { [weak self] in
            let audible = try? await asset.loadMediaSelectionGroup(for: .audible)
            let legible = try? await asset.loadMediaSelectionGroup(for: .legible)
            await MainActor.run {
                guard let self else { return }
                self.audibleGroup = audible
                self.legibleGroup = legible
                self.tracksGeneration &+= 1
            }
        }
    }

    @objc private func playedToEnd() {
        DispatchQueue.main.async { [weak self] in
            self?.isEnded = true
            self?.wantsPlaying = false
        }
    }

    @objc private func failedToPlayToEnd(_ notification: Notification) {
        let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
        DispatchQueue.main.async { [weak self] in
            self?.onFailure?(error?.localizedDescription ?? "playback stopped")
        }
    }

    private static func milliseconds(_ time: CMTime) -> Int64 {
        guard time.isNumeric, time.seconds.isFinite else { return 0 }
        return Int64((time.seconds * 1000).rounded())
    }
}

// MARK: - Phone overlay

/// Covers the phone's video area while the video is on the TV, under the player controls.
private final class AirPlayPhoneOverlay: UIView {
    private let stack = UIStackView()
    private let titleLabel = UILabel()
    private let hintLabel = PaddedLabel()
    private var hintHideWorkItem: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.zPosition = 10
        backgroundColor = .black
        isHidden = true

        let icon = UIImageView(image: UIImage(systemName: "airplayvideo"))
        icon.tintColor = UIColor(white: 1, alpha: 0.85)
        icon.contentMode = .scaleAspectFit
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 44, weight: .regular)

        titleLabel.textColor = UIColor(white: 1, alpha: 0.85)
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 2

        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(titleLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        hintLabel.textColor = .white
        hintLabel.font = .preferredFont(forTextStyle: .subheadline)
        hintLabel.numberOfLines = 0
        hintLabel.textAlignment = .center
        hintLabel.backgroundColor = UIColor(white: 0.1, alpha: 0.85)
        hintLabel.layer.cornerRadius = 12
        hintLabel.layer.masksToBounds = true
        hintLabel.alpha = 0
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hintLabel)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            hintLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            hintLabel.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 72),
            hintLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.8),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(deviceName: String?) {
        if let deviceName {
            titleLabel.text = "Playing on \(deviceName)"
        }
        stack.isHidden = deviceName == nil
        backgroundColor = deviceName == nil ? .clear : .black
        refreshVisibility()
    }

    func showHint(_ text: String) {
        hintLabel.text = text
        hintHideWorkItem?.cancel()
        UIView.animate(withDuration: 0.25) { self.hintLabel.alpha = 1 }
        refreshVisibility()
        let hide = DispatchWorkItem { [weak self] in self?.hideHint() }
        hintHideWorkItem = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: hide)
    }

    func hideHint() {
        hintHideWorkItem?.cancel()
        hintHideWorkItem = nil
        UIView.animate(withDuration: 0.25, animations: { self.hintLabel.alpha = 0 }) { _ in
            self.refreshVisibility()
        }
    }

    private func refreshVisibility() {
        isHidden = stack.isHidden && hintLabel.alpha == 0 && hintHideWorkItem == nil
    }
}

private final class PaddedLabel: UILabel {
    private let insets = UIEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: insets))
    }

    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: size.width + insets.left + insets.right, height: size.height + insets.top + insets.bottom)
    }

    override func textRect(forBounds bounds: CGRect, limitedToNumberOfLines numberOfLines: Int) -> CGRect {
        let rect = super.textRect(forBounds: bounds.inset(by: insets), limitedToNumberOfLines: numberOfLines)
        return rect.inset(by: UIEdgeInsets(top: -insets.top, left: -insets.left, bottom: -insets.bottom, right: -insets.right))
    }
}

// MARK: - External display

/// Owns the window iOS gives the app on a mirrored or connected TV. Without it iOS mirrors the phone's
/// screen; with it the TV shows the video full screen while a player is on it, and a placeholder otherwise.
final class ExternalDisplay {
    static let shared = ExternalDisplay()
    static let didChange = Notification.Name("NuvioExternalDisplayDidChange")

    private var window: UIWindow?
    private var controller: ExternalDisplayViewController? { window?.rootViewController as? ExternalDisplayViewController }

    /// The view mpv's layer goes into on the TV, or nil without an external display.
    var videoHost: UIView? { controller?.videoHost }

    fileprivate func connect(_ scene: UIWindowScene) {
        let window = UIWindow(windowScene: scene)
        window.rootViewController = ExternalDisplayViewController()
        window.isHidden = false
        self.window = window
        InAppLogBridge.shared.info(tag: "AirPlay", message: "external display connected \(Int(scene.screen.bounds.width))x\(Int(scene.screen.bounds.height))")
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    fileprivate func disconnect(_ scene: UIScene) {
        guard window?.windowScene === scene else { return }
        window = nil
        InAppLogBridge.shared.info(tag: "AirPlay", message: "external display disconnected")
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    func setShowsVideo(_ showsVideo: Bool) {
        controller?.setShowsVideo(showsVideo)
    }

    /// Called by the video host when the TV window lays out, so the player can resize its drawable.
    var onVideoHostLayout: (() -> Void)?
}

final class ExternalDisplaySceneDelegate: UIResponder, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        ExternalDisplay.shared.connect(windowScene)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        ExternalDisplay.shared.disconnect(scene)
    }
}

private final class ExternalDisplayViewController: UIViewController {
    let videoHost = LayoutReportingView()
    private let placeholder = UIStackView()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        videoHost.frame = view.bounds
        videoHost.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        videoHost.backgroundColor = .black
        videoHost.layer.masksToBounds = true
        videoHost.onLayout = { ExternalDisplay.shared.onVideoHostLayout?() }
        view.addSubview(videoHost)

        let title = UILabel()
        title.text = "Nuvio"
        title.textColor = .white
        title.font = .systemFont(ofSize: 64, weight: .bold)
        let subtitle = UILabel()
        subtitle.text = "Play something on your phone to watch it here."
        subtitle.textColor = UIColor(white: 1, alpha: 0.7)
        subtitle.font = .systemFont(ofSize: 28, weight: .regular)
        placeholder.axis = .vertical
        placeholder.alignment = .center
        placeholder.spacing = 16
        placeholder.addArrangedSubview(title)
        placeholder.addArrangedSubview(subtitle)
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    func setShowsVideo(_ showsVideo: Bool) {
        loadViewIfNeeded()
        placeholder.isHidden = showsVideo
    }
}

private final class LayoutReportingView: UIView {
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}
