import Foundation
import UIKit
import AVFoundation
import MediaPlayer
import CoreLocation

/// One player shared by the phone UI and the CarPlay screen.
///
/// Plays the original file (true direct play, like the Plex app) with VLC, through
/// `StreamProxy`, which keeps minutes of video cached on the phone so dead zones don't
/// stop playback. Also handles resume, progress sync to Plex and "mark watched".
@MainActor
final class PlaybackManager: NSObject, ObservableObject {
    static let shared = PlaybackManager()

    struct Track: Identifiable, Hashable {
        let id: Int32
        let name: String
    }

    /// A video is loaded (playing, paused or loading).
    @Published private(set) var isActive = false
    @Published private(set) var current: PlexItem?
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    /// Picture in picture can be started for this video / is showing now.
    @Published private(set) var pipReady = false
    @Published private(set) var pipActive = false
    private var pipFromButton = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    /// Seconds of video downloaded past the current position.
    @Published private(set) var bufferedAhead: Double = 0
    @Published private(set) var errorMessage: String?
    /// A fix Ice can offer on the error screen.
    enum ErrorFix {
        case removeDeadCopy(item: PlexItem, mediaIDs: [Int], fromStart: Bool)
        case replace(PlexItem)
    }
    @Published private(set) var errorFix: ErrorFix?
    /// The server refuses the file (503, 404…) while it should be playing: shown instead of a bare spinner.
    @Published private(set) var serverRefusal = 0
    /// The download from Plex is failing (no signal). Playback continues from the cache.
    @Published private(set) var offline = false
    /// Out of signal AND out of cached video: we're waiting for coverage.
    @Published private(set) var waitingForSignal = false
    /// Whether the phone's player screen should be showing (stays up between episodes).
    @Published var showPlayerUI = false {
        didSet { applyZoom() }
    }
    /// True when the CarPlay screen (jailbreak build) is showing the video.
    @Published var carScreenActive = false {
        didSet { updateMotionMonitoring(); applyZoom() }
    }
    /// True while playback is held because the vehicle is moving.
    @Published private(set) var heldForMotion = false

    /// The episode after the current one (nil for movies or the last episode).
    @Published private(set) var nextItem: PlexItem?
    /// Intro / credits currently on screen that can be skipped.
    @Published private(set) var skipMarker: PlexMarker?
    /// Seconds left before the next episode starts; non-nil while the Up Next card shows.
    @Published private(set) var upNextSeconds: Int?
    /// Moving to another episode.
    @Published private(set) var switching = false
    @Published private(set) var subtitleDelayMs = 0
    /// Name of the speaker/headphones/car the sound is going to (e.g. "Silverado").
    @Published private(set) var audioOutputName = ""
    /// Short message shown on the video for a few seconds.
    @Published private(set) var toast: String?
    /// Name of the Apple TV (or other AirPlay screen) the video is playing on, while it is.
    @Published private(set) var castingTo: String?
    /// CarTV (or another DLNA screen) picked with the Cast button. Videos play there — the screen fetches them
    /// from Plex itself — until "Play on this iPhone" is picked.
    @Published private(set) var castDevice: DLNADevice?
    /// A Live TV channel is playing (no Plex, no seeking; back/forward change the channel).
    @Published private(set) var isLive = false
    @Published private(set) var liveChannel: LiveChannel?
    /// "Ch 301 · Hockey (23m left) · Next 7:30 PM: News", refreshed while it plays.
    @Published private(set) var liveLine = ""
    /// The channel list it was picked from, for channel up / down.
    private(set) var liveList: [LiveChannel] = []
    private var liveLineAt = Date.distantPast

    static let upNextCountdown = 10
    private var markers: [PlexMarker] = []
    private var upNextCancelled = false
    private var upNextDeadline: Date?
    private var skippedMarkers = Set<Double>()
    private var pendingSubtitles: [URL] = []
    /// Subtitles start off (like Plex), whatever the file marks as default. These hold Plex's choice
    /// for this video and anything picked in the app, so a reopened player shows the same thing.
    private var pickedSubtitle: Int32?
    /// English audio first, whatever the file marks as default (unless you pick a track yourself).
    private var pickedAudio = false
    private var audioCheckUntil = Date.distantPast
    private var plexEmbeddedSubtitle: Int?       // 1 = first subtitle track inside the file
    private var plexExternalSubtitle: URL?
    /// Subtitle files fetched to the phone (server address → local copy); VLC is given the local copy.
    private var subtitleFiles: [URL: URL] = [:]
    private var routeObserver: NSObjectProtocol?
    private var toastTask: Task<Void, Never>?

    /// The view VLC draws into. It moves between the phone and car screens.
    let videoView: UIView = {
        let v = UIView()
        v.backgroundColor = .black
        v.isUserInteractionEnabled = false
        return v
    }()

    private var vlc: VideoEngine?
    // AirPlay: the video is handed to Apple's player, which sends it to the TV (the TV fetches it from Plex itself).
    private var av: AVPlayer?
    private var avView: AVPlayerHostView?
    private var avTimeObserver: Any?
    private var avObservers: [NSKeyValueObservation] = []
    private var avEndObserver: NSObjectProtocol?
    private var avSession = ""
    private var avPendingSeek: Double?
    // DLNA casting (CarTV): Ice is the remote; it asks the screen every 2 s where it is.
    private var castPoll: Timer?
    private var castGeneration = 0
    private var castPolling = false
    private var castSawPlaying = false
    private var castStartedAt = Date()
    private var castCompatible = false     // sending Plex's converted stream instead of the original file
    private var castStartRetries = 0
    private var castBase: Double = 0       // the converted stream starts here, so the screen's 0:00 is this
    private var castSession = ""
    private var castPendingSeek: Double?
    private var castSeekTries = 0          // resume-spot seeks sent for this video
    private var castFromCache = false      // the screen is reading Ice's cache (not Plex directly)
    private var castRestarts = 0           // times the video was handed to the screen again after it stopped
    private var castLastAt: Double = -1     // the screen's last reported spot
    private var castLastMove = Date()       // when that spot last changed
    private var castStarved = false         // the screen ran out of loaded video (dead zone)
    private var castRecoveries = 0          // handed over again after running dry, for this video
    /// Casting: the file's subtitle tracks are hidden from the screen unless you turn them on here.
    @Published private(set) var castSubtitlesOn = false
    private let keepAlive = KeepAlive()
    private var castFailures = 0
    private var proxy: StreamProxy?
    /// The next episode's first ~20 seconds, fetched near the end of this one so it starts at once.
    private var preload: (key: String, proxy: StreamProxy, url: URL, item: PlexItem, after: PlexItem?)?
    private var preloadPending: String?
    /// The video whose info page is open, ~10 s from where Play would start.
    private var warmed: (key: String, proxy: StreamProxy, url: URL, item: PlexItem, after: PlexItem?)?
    private var warmedAt: Double = 0
    private var mediaURL: URL?
    private var reportTimer: Timer?
    private var watchdog: Timer?
    private let location = CLLocationManager()
    private let calls = CallWatch()
    /// Paused by Ice for a phone call (or another app taking the sound).
    private var interrupted = false
    /// …and it was a call, so opening Ice later may carry on (not after another app's music or video).
    private var interruptedByCall = false
    /// It was playing when that started: carry on by itself afterwards.
    private var resumeAfterInterruption = false
    /// The player was cut off by an interruption: it must be reopened, a plain play stays frozen.
    private var needsReopen = false

    /// What the user wants (playing vs paused).
    private var wantsPlay = false
    private var lastProgress = Date()
    private var lastTimeValue: Double = -1
    private var hasPlayedSinceStart = false
    private var restartsWithoutPlaying = 0
    private var restartPending = false
    private var pausedAt: Date?
    private var stuckLogged = false

    private func ts(_ t: Double) -> String {
        let s = Int(max(t, 0))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    private var state: AppState { AppState.shared }
    private var client: PlexClient { AppState.shared.client }

    private override init() {
        super.init()
        location.delegate = self
        setupRemoteCommands()
        audioOutputName = Self.currentOutputName()
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.audioRouteChanged() }
        }
        calls.changed = { [weak self] on in
            Task { @MainActor in
                if on { self?.interruptionBegan("phone call") } else { self?.callsEnded() }
            }
        }
        calls.start()
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            let info = n.userInfo ?? [:]
            let type = (info[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            let opts = AVAudioSession.InterruptionOptions(rawValue: info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            // Reason 1 = "app was suspended": reported late, after coming back. Nothing is interrupting now.
            let late = (info["AVAudioSessionInterruptionReasonKey"] as? UInt) == 1
            Task { @MainActor in
                guard let self, self.castDevice == nil else { return }
                if type == .began, !late { self.interruptionBegan("another app took the sound") }
                if type == .ended, !self.calls.onCall { self.interruptionEnded(resume: opts.contains(.shouldResume)) }
            }
        }
        // iOS doesn't always report the end of an interruption: check when Ice is opened again.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.callsEnded() }
        }
    }

    // MARK: - Phone calls

    /// A call (or another app) takes over: pause here, on the AirPlay TV or on the car screen. Loading carries on.
    private func interruptionBegan(_ why: String) {
        guard isActive else { return }
        // iOS may report the lost sound a moment before the call itself.
        interruptedByCall = calls.onCall || (interrupted && interruptedByCall)
        guard !interrupted else { return }
        interrupted = true
        if castDevice == nil { needsReopen = true }
        resumeAfterInterruption = wantsPlay
        IceLog.info("INTERRUPTED (\(why)) at \(ts(currentTime)); \(wantsPlay ? "pausing, will carry on afterwards" : "was already paused")")
        guard wantsPlay else { return }
        wantsPlay = false
        isPlaying = false
        restartPending = false          // a reopen on its way would only freeze during the call
        lastProgress = Date()
        if let dev = castDevice {
            Task { do { try await DLNA.pause(dev) } catch { IceLog.info("CAST: pause for the call refused: \(error.localizedDescription)") } }
        } else if let av {
            av.pause()
        } else {
            vlc?.pause()
            pausedAt = Date()
        }
        reportNow()
    }

    private func callsEnded() {
        guard interrupted, interruptedByCall else { return }
        // A moment for iOS to hand the sound back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            Task { @MainActor in
                guard let self, !self.calls.onCall else { return }
                self.interruptionEnded(resume: true)
            }
        }
    }

    private func interruptionEnded(resume: Bool) {
        guard interrupted else { return }
        interrupted = false
        let go = resume && resumeAfterInterruption && isActive && !wantsPlay && !heldForMotion
        resumeAfterInterruption = false
        IceLog.info("Interruption over; \(go ? "carrying on" : "staying paused") at \(ts(currentTime))")
        if go { togglePlayPause() }
    }

    // MARK: - Start / stop

    private var playGen = 0

    /// Plays an item. Movies/episodes play directly; a show plays its next episode.
    func play(_ item: PlexItem, fromStart: Bool = false) async {
        // Each start gets a number; a newer tap or closing the player makes older starts stop at their next
        // step, so a slow older request can never take over from the newer one (or start after you closed it).
        playGen &+= 1
        let gen = playGen
        warmGen &+= 1          // a warm-up still on its way is no longer wanted once Play is tapped
        errorMessage = nil
        errorFix = nil
        showPlayerUI = true
        var target = item
        if item.type == "show" {
            let next = try? await client.nextEpisode(showKey: item.ratingKey.value)
            guard gen == playGen else { return }
            guard let next else {
                errorMessage = "No episodes found."
                return
            }
            target = next
        }
        // Always ask the server for the latest details: the list this came from may be minutes old, and its
        // resume point with it (that's what restarted videos a couple of minutes back).
        // A downloaded video doesn't wait long on the server (it may be out of reach): 4 s, then it plays
        // from the phone with the resume spot it saved.
        let downloaded = Downloads.shared.localFile(target.ratingKey.value)
        let key = target.ratingKey.value
        let c = client
        let fresh: PlexItem?
        if downloaded != nil {
            fresh = await withTaskGroup(of: PlexItem?.self) { g -> PlexItem? in
                g.addTask { try? await c.metadata(key) }
                g.addTask { try? await Task.sleep(nanoseconds: 4_000_000_000); return nil }
                let first = await g.next() ?? nil
                g.cancelAll()
                return first
            }
        } else {
            fresh = try? await client.metadata(key, checkFiles: true)
        }
        guard gen == playGen else { return }
        if let fresh { target = fresh }
        // The version Plex will really send (it refuses the others with 503); a version whose file is gone is
        // never the one tried.
        if downloaded == nil, fresh != nil {
            let (picked, check) = await c.chooseVersion(target)
            guard gen == playGen else { return }
            target = picked
            if let p = PlexClient.versionProblem(target, check) {
                await stop(reportOnly: true)
                guard gen == playGen else { return }
                switch p.kind {
                case .dead: errorFix = .removeDeadCopy(item: target, mediaIDs: p.deadIDs, fromStart: fromStart)
                case .missing: errorFix = nil      // also what a storage outage looks like: never offer Replace
                case .refused, .other: errorFix = .replace(target)
                }
                errorMessage = p.message
                return
            }
        }
        if downloaded != nil, fresh == nil, let saved = Downloads.shared.entry(key)?.asItem() {
            target = saved
        }

        await stop(reportOnly: true)
        guard gen == playGen else { return }

        guard let remote = client.directURL(for: target) ?? downloaded else {
            errorMessage = "Couldn't find the file for this video."
            return
        }

        current = target
        isLive = false
        liveChannel = nil
        liveList = []
        nextItem = nil
        markers = []
        skipMarker = nil
        upNextSeconds = nil
        upNextDeadline = nil
        upNextCancelled = false
        skippedMarkers = []
        pendingSubtitles = []
        pickedSubtitle = nil
        pickedAudio = false
        audioCheckUntil = Date().addingTimeInterval(25)
        plexEmbeddedSubtitle = nil
        plexExternalSubtitle = nil
        subtitleFiles = [:]
        subtitleDelayMs = 0
        duration = Double(target.duration ?? 0) / 1000
        var resume = fromStart ? 0 : Double(target.viewOffset ?? 0) / 1000
        if duration > 0, resume > duration - 120 { resume = 0 }  // nearly done: start over
        currentTime = resume
        IceLog.info("PLAY \(target.grandparentTitle.map { $0 + " " } ?? "")\(target.title ?? "") (key \(target.ratingKey.value)) from \(ts(resume))")
        pausedAt = nil
        hasPlayedSinceStart = false
        restartsWithoutPlaying = 0
        isActive = true
        isBuffering = true

        // Route through the on-phone cache when we know the file size (almost always).
        var url = remote
        var fromInfoPage = false
        // A warmed/preloaded video is only used if it's the very same file the fresh details point to (same
        // server address path: part id + file timestamp); a replaced file starts fresh.
        let file = remote.path
        if preload?.key != target.ratingKey.value, let w = warmed, w.key == target.ratingKey.value,
           w.proxy.filePath == file {
            // Warmed up from its info page.
            warmed = nil
            preload = w
            fromInfoPage = true
        } else if let w = warmed {
            warmed = nil
            DispatchQueue.global(qos: .utility).async { w.proxy.stop() }
        }
        if let pre = preload, pre.key == target.ratingKey.value, pre.proxy.filePath == file {
            // Already preloaded: start from what's on the phone.
            preload = nil
            IceLog.info("Starting from the preloaded part")
            pre.proxy.promote()
            // The phone may have been asleep since: a server from before that can take the player's request and
            // never answer. If it can't be restarted, a new one is made below.
            let local = await pre.proxy.ensureListening(force: true)
            guard gen == playGen else {
                DispatchQueue.global(qos: .utility).async { pre.proxy.stop() }   // superseded while starting
                return
            }
            if let local {
                proxy = pre.proxy
                url = local
            } else {
                DispatchQueue.global(qos: .utility).async { pre.proxy.stop() }
            }
            if !fromInfoPage { preloadedExtras = (pre.key, pre.item, pre.after) }
        } else if let pre = preload {
            preload = nil
            DispatchQueue.global(qos: .utility).async { pre.proxy.stop() }
        }
        // Downloaded: the phone player and CarTV both read it straight from the downloaded file.
        if let file = downloaded, Self.airPlayRouteName() == nil {
            if let pre = proxy { proxy = nil; DispatchQueue.global(qos: .utility).async { pre.stop() } }
            let size = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.int64Value
                ?? target.firstPart?.size ?? 0
            let p = StreamProxy(remote: remote, size: size, duration: max(duration, 1), aheadSeconds: 60,
                                container: target.container, key: nil, localFile: file)
            let local = try? await p.start()
            guard gen == playGen else {
                DispatchQueue.global(qos: .utility).async { p.stop() }
                return
            }
            if let local {
                proxy = p
                url = local
                IceLog.info("Playing the downloaded copy from the phone")
            } else {
                url = file      // the phone player can also open the file directly
                DispatchQueue.global(qos: .utility).async { p.stop() }
            }
        }
        // Casting: the screen (on this same phone) reads the video from Ice's cache, so the load-ahead
        // and saved videos cover dead zones there too.
        if proxy == nil, downloaded == nil, Self.airPlayRouteName() == nil, let size = target.firstPart?.size, size > 0, duration > 0 {
            let p = StreamProxy(remote: remote, size: size, duration: duration,
                                aheadSeconds: state.aheadSeconds,
                                container: target.container, key: target.ratingKey.value)
            let local = try? await p.start()
            guard gen == playGen else {
                DispatchQueue.global(qos: .utility).async { p.stop() }   // superseded while starting
                return
            }
            if let local {
                proxy = p
                url = local
            } else {
                DispatchQueue.global(qos: .utility).async { p.stop() }  // fall back to streaming straight from Plex
            }
        }
        mediaURL = url

        wantsPlay = !heldForMotion
        if castDevice != nil {
            wantsPlay = true
            castRestarts = 0
            castStartRetries = 0
            castRecoveries = 0
            if current?.ratingKey.value != castSubtitlesKey { castSubtitlesOn = false }
            startCast(at: resume)
        } else if Self.airPlayRouteName() != nil { startAV(at: resume) } else { startVLC(at: resume) }
        startTimers()
        updateNowPlaying()
        fetchExtras(for: target)
    }

    /// Plays a Live TV channel straight from the provider. `list` is the channel list it was picked from.
    func playLive(_ ch: LiveChannel, list: [LiveChannel]) async {
        playGen &+= 1
        let gen = playGen
        warmGen &+= 1
        errorMessage = nil
        showPlayerUI = true
        guard let url = LiveTV.shared.streamURL(ch), let item = PlexItem.live(ch) else {
            errorMessage = "Couldn't open this channel."
            return
        }
        await stop(reportOnly: true)
        guard gen == playGen else { return }
        current = item
        isLive = true
        liveChannel = ch
        if !list.isEmpty { liveList = list } else if !liveList.contains(ch) { liveList = [ch] }
        nextItem = nil
        markers = []
        skipMarker = nil
        upNextSeconds = nil
        upNextDeadline = nil
        upNextCancelled = true
        skippedMarkers = []
        pendingSubtitles = []
        pickedSubtitle = nil
        pickedAudio = false
        audioCheckUntil = Date().addingTimeInterval(25)
        plexEmbeddedSubtitle = nil
        plexExternalSubtitle = nil
        subtitleFiles = [:]
        subtitleDelayMs = 0
        duration = 0
        currentTime = 0
        IceLog.info("PLAY Live TV: \(ch.name) (channel \(ch.num), id \(ch.id))")
        pausedAt = nil
        hasPlayedSinceStart = false
        restartsWithoutPlaying = 0
        isActive = true
        isBuffering = true
        mediaURL = url
        wantsPlay = !heldForMotion
        LiveTV.shared.watched(ch.id)
        LiveTV.shared.wantGuide([ch.id])
        refreshLiveLine(force: true)
        if castDevice != nil {
            wantsPlay = true
            castRestarts = 0
            castStartRetries = 0
            castRecoveries = 0
            startCast(at: 0)
        } else {
            startVLC(at: 0)
        }
        startTimers()
        updateNowPlaying()
    }

    /// Live TV: the next (+1) or previous (-1) channel in the list it was picked from.
    func channelStep(_ step: Int) {
        guard isLive, let cur = liveChannel, !liveList.isEmpty else { return }
        let i = liveList.firstIndex(of: cur) ?? 0
        let n = liveList.count
        let next = liveList[((i + step) % n + n) % n]
        guard next != cur else { return }
        Task { await playLive(next, list: liveList) }
    }

    private func refreshLiveLine(force: Bool = false) {
        guard isLive, let ch = liveChannel else { return }
        if !force && Date().timeIntervalSince(liveLineAt) < 15 { return }
        liveLineAt = Date()
        let (cur, nxt) = LiveTV.shared.nowNext(ch.id)
        var parts: [String] = []
        if ch.num > 0 { parts.append("Ch \(ch.num)") }
        if let cur { parts.append("\(cur.title) (\(LiveFormat.timeLeft(cur.left())) left)") }
        if let nxt { parts.append("Next \(LiveFormat.clock.string(from: nxt.start)): \(nxt.title)") }
        let line = parts.joined(separator: " · ")
        if line != liveLine {
            liveLine = line
            updateNowPlaying()
        }
    }

    /// Stops playback and saves the position to Plex.
    func stop(reportOnly: Bool = false) async {
        if !reportOnly {
            errorFix = nil
            playGen &+= 1          // closing the player cancels any start still on its way
            warmGen &+= 1          // ...and any warm-up still starting
            showPlayerUI = false
            resetZoom()
            if let w = warmed {
                warmed = nil
                DispatchQueue.global(qos: .utility).async { w.proxy.stop() }
            }
            if let pre = preload {
                preload = nil
                DispatchQueue.global(qos: .utility).async { pre.proxy.stop() }
            }
        }
        guard isActive, let item = current else {
            isActive = false
            return
        }
        let t = currentTime
        IceLog.info("STOP at \(ts(t))")
        reportTimer?.invalidate()
        reportTimer = nil
        watchdog?.invalidate()
        watchdog = nil

        closeEngine()
        stopAV()
        endCast(stopScreen: !reportOnly)
        let oldProxy = proxy
        proxy = nil
        mediaURL = nil
        DispatchQueue.global(qos: .utility).async { oldProxy?.stop() }

        isActive = false
        interrupted = false
        resumeAfterInterruption = false
        needsReopen = false
        current = nil
        let wasLive = isLive
        isLive = false
        liveChannel = nil
        liveLine = ""
        nextItem = nil
        skipMarker = nil
        upNextSeconds = nil
        upNextDeadline = nil
        isPlaying = false
        isBuffering = false
        offline = false
        waitingForSignal = false
        serverRefusal = 0
        bufferedAhead = 0
        wantsPlay = false
        restartPending = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        let durMs = Int(duration * 1000)
        let watched = !wasLive && duration > 0 && t / duration > 0.9
        let c = client
        let refresh = !reportOnly
        if duration > 0 && !wasLive {
            let frac = watched ? -1 : (t / duration < 0.01 ? -1 : t / duration)
            AppState.shared.stoppedWatching(key: item.ratingKey.value, at: frac)
            Downloads.shared.noteProgress(key: item.ratingKey.value, offsetMs: watched ? 0 : Int(t * 1000))
        }
        // Report in the background so the next video doesn't wait on these calls.
        Task {
            await c.reportTimeline(item: item, state: "stopped", timeMs: Int(t * 1000), durationMs: durMs)
            if watched { await c.markWatched(item.ratingKey.value); VideoStore.drop(key: item.ratingKey.value) }
            if refresh { await AppState.shared.refreshContinueWatching() }
        }
    }

    // MARK: - Mini player

    /// Pause and shrink to the mini player along the bottom of the app.
    // MARK: - Zoom (full-screen player on the phone only)

    @Published private(set) var zoomScale: CGFloat = 1
    private var zoomPan: CGSize = .zero
    private var zoomStep = 0

    private func applyZoom() {
        let on = showPlayerUI && !carScreenActive
        videoView.transform = on
            ? CGAffineTransform(translationX: zoomPan.width, y: zoomPan.height).scaledBy(x: zoomScale, y: zoomScale)
            : .identity
    }

    /// How much to enlarge the fitted picture so it fills the screen with no black bars.
    private func fillScale(_ given: CGSize) -> CGFloat {
        // Measure the real video area (the whole screen, notch included), not the safe area.
        let size = videoView.superview?.bounds.size ?? given
        guard size.width > 0, size.height > 0 else { return 1 }
        var aspect: CGFloat = 16.0 / 9.0
        if let v = vlc?.videoSize, v.width > 0, v.height > 0 { aspect = v.width / v.height }
        let fitW = min(size.width, size.height * aspect)
        let fitH = fitW / aspect
        return max(size.width / fitW, size.height / fitH)
    }

    /// Double tap in step mode: 1 of 3, 2 of 3, fill the screen, then back to normal.
    func zoomStepTap(in size: CGSize) {
        // After a pinch to a custom size, a double tap goes back to normal.
        if zoomStep < 0 { resetZoom(announce: true); return }
        let fill = fillScale(size)
        let levels: [CGFloat] = fill > 1.02 ? [1, 1 + (fill - 1) / 3, 1 + 2 * (fill - 1) / 3, fill] : [1, 1.1, 1.2, 1.33]
        zoomStep = (zoomStep + 1) % 4
        zoomScale = levels[zoomStep]
        zoomPan = .zero
        applyZoom()
    }

    /// Pinch mode: scale by `factor` and move by `dx`,`dy`, kept inside the screen.
    func pinch(factor: CGFloat, dx: CGFloat, dy: CGFloat, in size: CGSize) {
        let z = min(max(zoomScale * factor, 1), 4)
        if z != zoomScale || dx != 0 || dy != 0 { zoomStep = z == 1 ? 0 : -1 }
        zoomScale = z
        let size = videoView.superview?.bounds.size ?? size
        let maxX = (z - 1) * size.width / 2
        let maxY = (z - 1) * size.height / 2
        zoomPan = CGSize(width: min(max(zoomPan.width + dx, -maxX), maxX),
                         height: min(max(zoomPan.height + dy, -maxY), maxY))
        applyZoom()
    }

    func resetZoom(announce: Bool = false) {
        let was = zoomScale != 1
        zoomStep = 0
        zoomScale = 1
        zoomPan = .zero
        applyZoom()
        _ = was
    }

    func minimize() {
        if pipActive { showPlayerUI = false; return }
        if wantsPlay { togglePlayPause() }
        showPlayerUI = false
    }

    /// Back to the full-screen player from the mini player.
    func expand() {
        guard isActive else { return }
        if pipActive { vlc?.stopPiP() }
        showPlayerUI = true
    }

    // MARK: - Controls

    func togglePlayPause() {
        if interrupted, !wantsPlay {
            if calls.onCall, castDevice == nil {
                // The phone's sound belongs to the call: playing now would only freeze.
                resumeAfterInterruption = true
                showToast("On a call. Ice carries on when it ends.")
                return
            }
            interrupted = false
            resumeAfterInterruption = false
        }
        if let dev = castDevice, isActive, isLive {
            wantsPlay.toggle()
            isPlaying = wantsPlay
            lastProgress = Date()
            IceLog.info("CAST: you pressed \(wantsPlay ? "play" : "pause") (Live TV)")
            if wantsPlay {
                // A paused channel can't pick up where it was (the provider lets go of it): open it again, at live.
                castStartRetries = 0
                startCast(at: 0)
            } else {
                Task { do { try await DLNA.pause(dev) } catch { IceLog.info("CAST: pause refused: \(error.localizedDescription)") } }
            }
            updateNowPlaying()
            return
        }
        if let dev = castDevice, isActive {
            wantsPlay.toggle()
            isPlaying = wantsPlay
            let play = wantsPlay
            IceLog.info("CAST: you pressed \(play ? "play" : "pause") at \(ts(currentTime))")
            Task { do { if play { try await DLNA.play(dev) } else { try await DLNA.pause(dev) } }
                   catch { IceLog.info("CAST: \(play ? "play" : "pause") refused: \(error.localizedDescription)") } }
            lastProgress = Date()
            reportNow()
            return
        }
        if let av {
            if wantsPlay { wantsPlay = false; av.pause() } else {
                if heldForMotion { return }
                if needsReopen { needsReopen = false; try? AVAudioSession.sharedInstance().setActive(true) }
                wantsPlay = true
                av.play()
            }
            isPlaying = wantsPlay
            lastProgress = Date()
            reportNow()
            return
        }
        guard let vlc else { return }
        if wantsPlay {
            wantsPlay = false
            vlc.pause()
            pausedAt = Date()
            IceLog.info("You paused at \(ts(currentTime))")
        } else {
            if heldForMotion { return }
            wantsPlay = true
            let pausedFor = pausedAt.map { Date().timeIntervalSince($0) } ?? 0
            pausedAt = nil
            IceLog.info("You pressed play at \(ts(currentTime)) after \(Int(pausedFor)) s paused")
            if needsReopen {
                needsReopen = false
                do { try AVAudioSession.sharedInstance().setActive(true) } catch {
                    IceLog.info("Sound not handed back yet: \(error.localizedDescription)")
                }
                IceLog.info("After an interruption: reopening at \(ts(currentTime))")
                restartVLC(now: true)
            } else if pausedFor > 120 {
                // After a long pause the connections behind the player may have gone stale (or iOS shut the
                // phone's local server down while it sat locked). Reopen fresh at the same spot, like Plex does.
                IceLog.info("Long pause: reopening at \(ts(currentTime))")
                restartVLC(now: true)
            } else {
                vlc.play()
            }
        }
        isPlaying = wantsPlay
        lastProgress = Date()
        reportNow()
    }

    func skip(_ seconds: Double) {
        if isLive {
            // Live TV: the ±10 buttons (lock screen, steering wheel) change the channel instead.
            channelStep(seconds > 0 ? 1 : -1)
            return
        }
        seek(to: currentTime + seconds)
    }

    func seek(to seconds: Double) {
        if isLive { return }
        let clamped = max(0, duration > 0 ? min(seconds, duration - 2) : seconds)
        if castDevice != nil, isActive {
            castSeek(to: clamped)
            return
        }
        if let av {
            av.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
            currentTime = clamped
            lastProgress = Date()
            reportNow()
            return
        }
        guard let vlc else { return }
        vlc.seek(to: clamped)
        currentTime = clamped
        lastProgress = Date()
        reportNow()
    }

    // MARK: - Audio & subtitle tracks

    var audioTracks: [Track] { (vlc?.audioTracks ?? []).map { Track(id: $0.0, name: $0.1) } }
    var subtitleTracks: [Track] { (vlc?.subtitleTracks ?? []).map { Track(id: $0.0, name: $0.1) } }
    var currentAudioTrack: Int32 { vlc?.audioTrack ?? -1 }
    var currentSubtitleTrack: Int32 { vlc?.subtitleTrack ?? -1 }

    func selectAudioTrack(_ id: Int32) {
        pickedAudio = true
        vlc?.audioTrack = id
        objectWillChange.send()
    }

    func selectSubtitleTrack(_ id: Int32) {
        pickedSubtitle = id
        vlc?.subtitleTrack = id
        objectWillChange.send()
    }

    // MARK: - VLC

    private func startVLC(at seconds: Double) {
        guard let url = mediaURL else { return }
        let options = [
            // The cache server is local, so VLC itself only needs a short buffer; starts fast.
            isLive ? ":network-caching=3000" : ":network-caching=1200",
            // Don't let VLC switch on a subtitle the file marks as default (we choose; see applySubtitleChoice).
            ":sub-language=none",
            // English audio first, whatever the file marks as default (VLC falls back to the default if none).
            ":audio-language=en,eng,English",
        ]
        let player = VideoEngine(url: url, options: options, startAt: isLive ? 0 : seconds, live: isLive, view: videoView, autoPiP: state.autoPiP)
        player.onState = { [weak self, weak player] _ in
            MainActor.assumeIsolated { if let self, let player, self.vlc === player { self.vlcStateChanged() } }
        }
        player.onTime = { [weak self, weak player] t in
            MainActor.assumeIsolated { if let self, let player, self.vlc === player { self.vlcTimeChanged(t) } }
        }
        player.onPiPReady = { [weak self] in MainActor.assumeIsolated { self?.pipReady = true } }
        player.onPiPChange = { [weak self] on in MainActor.assumeIsolated { self?.pipChanged(on) } }
        player.remote = self
        vlc = player

        lastProgress = Date()
        lastTimeValue = -1
        player.play()
        if !wantsPlay {
            // VLC needs play() to open the file; pause right after if we're held.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, !self.wantsPlay else { return }
                self.vlc?.pause()
            }
        }
    }

    /// Something went wrong inside VLC. Reopen at the same spot (the cache still has the data).
    private func restartVLC(now: Bool = false, why: String = "") {
        guard isActive, !restartPending else { return }
        if !why.isEmpty { IceLog.info("RECONNECT: \(why) at \(ts(currentTime)) [loaded \(Int(bufferedAhead)) s, offline \(offline), proxy up \(proxy?.listening ?? false)]") }
        if !hasPlayedSinceStart {
            restartsWithoutPlaying += 1
            if restartsWithoutPlaying > 3 {
                if isLive {
                    errorMessage = "This channel couldn't be played. It may be off the air, or the provider is busy."
                } else {
                    errorMessage = "This video couldn't be played. Checking why…"
                    if let item = current { Task { await explainFailure(item) } }
                }
                return
            }
        }
        restartPending = true
        let at = currentTime
        DispatchQueue.main.asyncAfter(deadline: .now() + (now ? 0 : 2)) { [weak self] in
            guard let self, self.isActive, self.restartPending else { return }
            Task { @MainActor in
                // iOS may have shut the local server down in the background: bring it back (cache kept).
                // Video is loaded but the player gets none of it: don't trust that it's up.
                if let p = self.proxy, let url = await p.ensureListening(force: self.bufferedAhead > 5) { self.mediaURL = url }
                guard self.isActive, self.restartPending else { return }
                self.restartPending = false
                self.closeEngine()
                IceLog.info("Reopening at \(self.ts(at))")
                self.startVLC(at: at)
            }
        }
    }

    fileprivate func vlcStateChanged() {
        guard let p = vlc else { return }
        switch p.state {
        case .playing:
            if !hasPlayedSinceStart || stuckLogged { IceLog.info("Playing at \(ts(currentTime))") }
            stuckLogged = false
            applyDelays(to: p)   // also after reconnecting from a dead zone (new player)
            hasPlayedSinceStart = true
            restartsWithoutPlaying = 0
            applySubtitleChoice()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.applySubtitleChoice() }
            addPendingSubtitles()
            if !wantsPlay || heldForMotion { p.pause() }
            if duration <= 0, !isLive, p.length > 0 { duration = p.length }
        case .ended where isLive:
            restartVLC(why: "the channel's stream ended")
        case .ended:
            if duration > 0 && currentTime >= duration - 20 {
                Task { await finished() }
            } else {
                restartVLC(why: "video ended early (data hiccup)")
            }
        case .failed:
            restartVLC(why: "player error")
        default:
            break
        }
        isPlaying = wantsPlay
        updateNowPlaying()
    }

    private func vlcTimeChanged(_ t: Double) {
        if abs(t - lastTimeValue) > 0.01 { lastProgress = Date() }
        lastTimeValue = t
        currentTime = t
    }

    private func closeEngine() {
        guard vlc != nil else { return }
        vlc?.close()
        vlc = nil
        pipReady = false
        pipActive = false
    }

    // MARK: - Picture in picture

    /// The button in the player: float the video and leave the full-screen player, so Ice can be used under it.
    func startPiP() {
        guard pipReady, let vlc else { return }
        IceLog.info("PiP: button pressed at \(ts(currentTime)) (\(vlc.pipStatus))")
        pipFromButton = true
        vlc.startPiP()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            Task { @MainActor in
                guard let self, self.pipFromButton, !self.pipActive else { return }
                self.pipFromButton = false
                IceLog.info("PiP: didn't open (\(self.vlc?.pipStatus ?? "no video"))")
                self.showToast("The small window didn't open. Try again in a moment.")
            }
        }
    }

    private func pipChanged(_ on: Bool) {
        guard pipActive != on else { return }
        pipActive = on
        IceLog.info("PiP: \(on ? "on" : "off") at \(ts(currentTime))")
        vlc?.refreshPiP()
        if on {
            if pipFromButton { showPlayerUI = false }
            pipFromButton = false
            return
        }
        // Closed with its X, or the button that goes back to the app? iOS doesn't say: Ice is either in front now or not.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            Task { @MainActor in
                guard let self, self.isActive, !self.pipActive else { return }
                if UIApplication.shared.applicationState == .background {
                    if self.wantsPlay { self.togglePlayPause() }
                } else {
                    self.showPlayerUI = true
                }
            }
        }
    }

    // MARK: - Timers

    private func startTimers() {
        reportTimer?.invalidate()
        reportTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reportNow() }
        }
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.watchdogTick() }
        }
    }

    /// Every second: buffer readout, buffering spinner, signal status.
    private func watchdogTick() {
        guard isActive else { return }
        if let p = proxy, p.storageFailed, castDevice == nil, let item = current, let direct = client.directURL(for: item) {
            // The phone can't save the video (full?), and the relay can only play what it saved: carry on
            // streaming straight from Plex at the same spot.
            IceLog.info("Phone storage failed while saving the video: playing straight from Plex instead")
            proxy = nil
            DispatchQueue.global(qos: .utility).async { p.stop() }
            mediaURL = direct
            restartVLC(now: true, why: "phone storage full")
            return
        }
        if castDevice != nil && isLive {
            bufferedAhead = 0           // the screen plays it by itself; castTick looks after it
            refreshLiveLine()
            return
        }
        if castDevice != nil {
            if castFromCache, let snap = proxy?.snapshot() {
                bufferedAhead = Double(snap.bufferedBytes) / snap.bytesPerSecond
                offline = snap.offline
            } else {
                bufferedAhead = 0
            }
            updateMarkers()
            preloadNextIfNeeded()
            return
        }
        if let av {
            isBuffering = wantsPlay && av.timeControlStatus == .waitingToPlayAtSpecifiedRate
            updateMarkers()
            return
        }
        if let snap = proxy?.snapshot() {
            bufferedAhead = Double(snap.bufferedBytes) / snap.bytesPerSecond
            offline = snap.offline
            if serverRefusal != snap.refused { serverRefusal = snap.refused }
        }
        let stalled = wantsPlay && !heldForMotion && Date().timeIntervalSince(lastProgress) > 1.5
        isBuffering = stalled
        waitingForSignal = stalled && offline
        // Stuck while it should be playing: reopen at the same spot. Quickly when the video is already loaded
        // (the player itself is stuck), after longer when waiting on the connection (the cache retries on its own).
        let stuck = Date().timeIntervalSince(lastProgress)
        if stalled && hasPlayedSinceStart {
            if !stuckLogged && stuck > 5 {
                stuckLogged = true
                IceLog.info("Stuck at \(ts(currentTime)) [loaded \(Int(bufferedAhead)) s, offline \(offline), proxy up \(proxy?.listening ?? false)]")
            }
            if (bufferedAhead > 5 && stuck > 10) || (proxy.map { !$0.listening } ?? false) || stuck > (isLive ? 12 : 30) {
                lastProgress = Date()     // give the reopen time before trying again
                restartVLC(why: bufferedAhead > 5 ? "frozen with video loaded" : "stuck \(Int(stuck)) s")
            }
        } else if stalled, !hasPlayedSinceStart, !isLive, proxy != nil, errorMessage == nil, !restartPending,
                  bufferedAhead > 5, stuck > 10 {
            // Never started, though the video is on the phone. (Nothing loaded yet = slow connection: keep waiting.)
            lastProgress = Date()
            restartVLC(now: true, why: "didn't start with video loaded")
        }
        updateMarkers()
        if hasPlayedSinceStart { applySubtitleChoice(); preferEnglishAudio() }
        if isLive {
            refreshLiveLine()
            return
        }
        preloadNextIfNeeded()
    }

    // MARK: - Next-episode preload

    /// An info page is open: fetch ~10 s from where Play would start, so it starts at once.
    /// Skipped while something is playing, so it never takes that video's bandwidth.
    func warm(_ item: PlexItem) {
        if (isActive && wantsPlay) || castDevice != nil { return }
        if Downloads.shared.localFile(item.ratingKey.value) != nil { return }   // plays from the phone anyway
        guard item.isPlayable, let remote = client.directURL(for: item), let size = item.firstPart?.size, size > 0,
              let durMs = item.duration, durMs > 0 else { return }
        let dur = Double(durMs) / 1000
        var at = Double(item.viewOffset ?? 0) / 1000
        if at > dur - 120 { at = 0 }
        let key = item.ratingKey.value
        if let w = warmed, w.key == key, abs(warmedAt - at) < 5 { return }
        if let w = warmed {
            warmed = nil
            DispatchQueue.global(qos: .utility).async { w.proxy.stop() }
        }
        let p = StreamProxy(remote: remote, size: size, duration: dur, aheadSeconds: state.aheadSeconds,
                            container: item.container, preloadSeconds: 10, preloadAt: at,
                            key: item.ratingKey.value)
        warmedAt = at
        warmGen &+= 1
        let gen = warmGen
        Task {
            let local = try? await p.start()
            guard gen == warmGen, let local else {     // a newer warm-up took over meanwhile (or it failed)
                DispatchQueue.global(qos: .utility).async { p.stop() }
                return
            }
            if let old = warmed { DispatchQueue.global(qos: .utility).async { old.proxy.stop() } }
            warmed = (key, p, local, item, nil)
            p.setAllowed(true)
        }
    }

    private var preloadedExtras: (String, PlexItem, PlexItem?)?
    private var warmGen = 0

    /// With 5 minutes or less left, fetch the first ~20 s of the next episode so it starts at once.
    /// Only while this episode has a comfortable cushion loaded, so it never stalls the one you're watching.
    private func preloadNextIfNeeded() {
        guard castDevice == nil || castFromCache, let item = current, hasPlayedSinceStart,
              duration > 0, duration - currentTime <= 300 else { return }
        let left = duration - currentTime
        // Last 5 minutes: keep loading this episode all the way to its end, whatever the buffer setting.
        proxy?.loadToEnd()
        guard let next = nextItem else { return }
        let key = next.ratingKey.value
        if let pre = preload, pre.key == key {
            // The next episode only loads once this one is loaded to the end, so it never takes its bandwidth.
            // A cast screen reads well ahead of what it shows, so there it's counted from the spot on screen.
            let loaded = castDevice != nil ? (proxy?.secondsLoaded(at: currentTime, duration: duration) ?? 0) : bufferedAhead
            pre.proxy.setAllowed(loaded >= max(left - 2, 0))
            return
        }
        guard preloadPending != key else { return }
        preloadPending = key
        let c = client
        let ahead = state.aheadSeconds
        Task {
            defer { if preloadPending == key { preloadPending = nil } }
            let full = (try? await c.details(key)) ?? next
            let after = try? await c.episode(adjacentTo: full, offset: 1)
            guard current?.ratingKey == item.ratingKey, nextItem?.ratingKey.value == key,
                  let remote = c.directURL(for: full), let size = full.firstPart?.size, size > 0,
                  let dur = full.duration, dur > 0 else { return }
            let p = StreamProxy(remote: remote, size: size, duration: Double(dur) / 1000,
                                aheadSeconds: ahead, container: full.container, preloadSeconds: 20,
                                key: full.ratingKey.value)
            guard let local = try? await p.start() else {
                DispatchQueue.global(qos: .utility).async { p.stop() }
                return
            }
            guard current?.ratingKey == item.ratingKey, nextItem?.ratingKey.value == key else {
                DispatchQueue.global(qos: .utility).async { p.stop() }
                return
            }
            if let old = preload { DispatchQueue.global(qos: .utility).async { old.proxy.stop() } }
            preload = (key, p, local, full, after)
        }
    }

    private func reportNow() {
        guard let item = current, isActive, !offline, !isLive else { updateNowPlaying(); return }
        let st = wantsPlay ? "playing" : "paused"
        let t = Int(currentTime * 1000)
        let d = Int(duration * 1000)
        Task { await client.reportTimeline(item: item, state: st, timeMs: t, durationMs: d) }
        updateNowPlaying()
    }

    /// End of video: mark watched and roll into the next episode (unless Up Next was cancelled).
    private func finished() async {
        guard let item = current else { return }
        currentTime = duration
        var next: PlexItem? = nil
        if !upNextCancelled {
            if let n = nextItem { next = n } else { next = await nextEpisode(after: item) }
        }
        await stop(reportOnly: next != nil)
        if let next {
            await client.markWatched(item.ratingKey.value)
            VideoStore.drop(key: item.ratingKey.value)
            await play(next, fromStart: true)
        }
    }

    // MARK: - Previous / next episode

    /// More than 5 seconds in: back to the start. Within the first 5 seconds: the previous episode.
    func previous() {
        if isLive { channelStep(-1); return }
        guard let item = current, !switching else { return }
        if currentTime > 5 || item.type != "episode" {
            seek(to: 0)
            if !wantsPlay { togglePlayPause() }
            return
        }
        switching = true
        Task {
            let prev = try? await client.episode(adjacentTo: item, offset: -1)
            if let prev {
                await switchTo(prev, markWatched: false)
            } else {
                switching = false
                seek(to: 0)
                showToast("This is the first episode")
            }
        }
    }

    func playNext() {
        if isLive { channelStep(1); return }
        guard let next = nextItem, !switching else { return }
        Task { await switchTo(next, markWatched: false) }
    }

    private func switchTo(_ other: PlexItem, markWatched: Bool) async {
        let leaving = current
        switching = true
        upNextSeconds = nil
        upNextDeadline = nil
        if markWatched, let leaving {
            let c = client
            Task { await c.markWatched(leaving.ratingKey.value); VideoStore.drop(key: leaving.ratingKey.value) }
        }
        await play(other, fromStart: true)
        switching = false
    }

    // MARK: - Skip intro / credits, Up Next

    private func fetchExtras(for item: PlexItem) {
        let c = client
        let early = preloadedExtras?.0 == item.ratingKey.value ? preloadedExtras : nil
        preloadedExtras = nil
        Task {
            let full = early != nil ? early?.1 : try? await c.details(item.ratingKey.value)
            let next = early != nil ? early?.2
                : (item.type == "episode" ? (try? await c.episode(adjacentTo: item, offset: 1)) : nil)
            guard let current, current.ratingKey == item.ratingKey else { return }
            markers = (full?.Marker ?? []).filter { $0.isIntro || $0.isCredits }
            nextItem = next
            let streams = full?.firstPart?.Stream ?? []
            let subKeys = streams.filter { $0.isExternalSubtitle }.compactMap { $0.key }
            // Fetched here with retries (Plex's first answer for a new subtitle can be broken, and VLC gives
            // up on the first error); VLC gets the copy on the phone.
            var files: [URL: URL] = [:]
            for k in subKeys {
                if let remote = c.streamURL(k), let local = await c.localSubtitle(k) { files[remote] = local }
            }
            guard self.current?.ratingKey == item.ratingKey else { return }
            subtitleFiles.merge(files) { _, new in new }
            pendingSubtitles = subKeys.compactMap { c.streamURL($0) }
            // Subtitles stay off until you turn one on here (Plex's per-video choice isn't used).
            if hasPlayedSinceStart {
                applySubtitleChoice()
                addPendingSubtitles()
            }
        }
    }

    private func addPendingSubtitles() {
        guard let vlc, !pendingSubtitles.isEmpty else { return }
        let subs = pendingSubtitles
        pendingSubtitles = []
        for url in subs {
            let chosen = pickedSubtitle == nil && url == plexExternalSubtitle
            if chosen { pickedSubtitle = Self.subtitleLoading }
            vlc.addSubtitle(subtitleFiles[url] ?? url, select: chosen)
            if chosen { rememberSubtitleWhenLoaded() }
        }
        objectWillChange.send()
    }

    /// Backup for audio-language: for the first seconds, switch to an English track if the file started
    /// on another language and has one.
    private func preferEnglishAudio() {
        guard !pickedAudio, Date() < audioCheckUntil, let p = vlc else { return }
        let tracks = p.audioTracks
        let ids = tracks.map { $0.0 }
        let names = tracks.map { $0.1.lowercased() }
        guard let cur = ids.firstIndex(of: p.audioTrack) else { return }
        if names[cur].contains("english") { return }
        if let i = names.indices.first(where: { ids[$0] >= 0 && names[$0].contains("english") && !names[$0].contains("commentary") }) {
            p.audioTrack = ids[i]
            objectWillChange.send()
        }
    }

    /// Marks "a subtitle you chose is being added; leave it alone until it's loaded".
    private static let subtitleLoading: Int32 = -2

    /// After adding a subtitle that should be on, remember VLC's number for it so it stays on.
    private func rememberSubtitleWhenLoaded() {
        Task { @MainActor [weak self] in
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, self.pickedSubtitle == Self.subtitleLoading else { return }
                if let id = self.vlc?.subtitleTrack, id >= 0 { self.pickedSubtitle = id; return }
            }
            if let self, self.pickedSubtitle == Self.subtitleLoading { self.pickedSubtitle = nil }
        }
    }

    /// Subtitles off unless you picked one here or in Plex (files can mark a track as default; Plex ignores that).
    /// Checked every second while playing, because VLC can switch a default-marked track on a moment after it starts.
    private func applySubtitleChoice() {
        guard let p = vlc else { return }
        let ids = p.subtitleTracks.map { $0.0 }.filter { $0 >= 0 }
        var want: Int32 = -1
        if let picked = pickedSubtitle {
            if picked == Self.subtitleLoading { return }
            want = picked
        } else if let n = plexEmbeddedSubtitle, n <= ids.count {
            want = ids[n - 1]
        } else if let ext = plexExternalSubtitle, pendingSubtitles.contains(ext) {
            return   // it gets switched on when it's added
        }
        if p.subtitleTrack != want {
            p.subtitleTrack = want
            objectWillChange.send()
        }
    }

    private func updateMarkers() {
        guard isActive, !switching else { skipMarker = nil; return }
        let t = currentTime
        let credits = markers.first { $0.isCredits && $0.end >= duration - 15 }
        let startAt: Double? = credits?.start ?? (duration > 180 ? duration - 30 : nil)
        if upNextCancelled, let s = startAt, t < s { upNextCancelled = false }  // rewound out of the credits

        // Casting: no early jump at the credits. The countdown only shows on the phone, so on the car screen
        // the episode just looked cut off (Dec 15, ~18 s early). It moves on when the video really ends.
        if castDevice == nil, let next = nextItem, !upNextCancelled, let s = startAt, t >= s, duration - t > 1 {
            if upNextDeadline == nil {
                upNextDeadline = Date().addingTimeInterval(Double(Self.upNextCountdown))
            } else if (!wantsPlay || isBuffering), let left = upNextSeconds {
                upNextDeadline = Date().addingTimeInterval(Double(left))  // hold the count while paused
            }
            let left = max(0, Int(ceil(upNextDeadline?.timeIntervalSinceNow ?? 0)))
            upNextSeconds = left
            skipMarker = nil
            if left <= 0 {
                Task { await switchTo(next, markWatched: true) }
            }
            return
        }
        upNextSeconds = nil
        upNextDeadline = nil

        let active = markers.first { t >= $0.start - 0.5 && t < $0.end - 1 }
        if let m = active, !skippedMarkers.contains(m.start) {
            skipMarker = m
        } else {
            skipMarker = nil
        }
    }

    func skipCurrentMarker() {
        guard let m = skipMarker else { return }
        skippedMarkers.insert(m.start)
        skipMarker = nil
        if m.isCredits && m.end >= duration - 15 {
            if let next = nextItem {
                Task { await switchTo(next, markWatched: true) }
            } else {
                seek(to: duration - 2)
            }
        } else {
            seek(to: m.end)
        }
    }

    func playUpNextNow() {
        guard let next = nextItem else { return }
        Task { await switchTo(next, markWatched: true) }
    }

    func cancelUpNext() {
        upNextCancelled = true
        upNextSeconds = nil
        upNextDeadline = nil
    }

    // MARK: - Subtitle timing & audio delay (remembered per audio output)

    func setSubtitleDelay(_ ms: Int) {
        subtitleDelayMs = ms
        vlc?.setSubtitleDelay(ms: ms)
    }

    var audioDelayMs: Int { state.audioDelays[audioOutputName] ?? 0 }

    func setAudioDelay(_ ms: Int) {
        var d = state.audioDelays
        d[audioOutputName] = ms == 0 ? nil : ms
        state.audioDelays = d
        vlc?.setAudioDelay(ms: ms)
        objectWillChange.send()
    }

    private func applyDelays(to p: VideoEngine) {
        p.setAudioDelay(ms: audioDelayMs)
        p.setSubtitleDelay(ms: subtitleDelayMs)
    }

    private func audioRouteChanged() {
        airPlayRouteChanged()
        let name = Self.currentOutputName()
        guard name != audioOutputName else { return }
        audioOutputName = name
        vlc?.setAudioDelay(ms: audioDelayMs)
        if isActive {
            let ms = audioDelayMs
            showToast("Audio: \(name)" + (ms != 0 ? "  ·  delay \(ms > 0 ? "+" : "")\(ms) ms" : ""))
        }
    }

    // MARK: - AirPlay

    /// The AirPlay device sound and video are going to (Apple TV, AirPlay TV, HomePod…), if any.
    static func airPlayRouteName() -> String? {
        AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }?.portName
    }

    /// Picked an AirPlay device (or went back to the phone) while something is playing: move the video over.
    private func airPlayRouteChanged() {
        guard isActive, current != nil, castDevice == nil else { return }
        let onAirPlay = Self.airPlayRouteName() != nil
        if onAirPlay && av == nil {
            let at = currentTime
            closeEngine()
            startAV(at: at)
        } else if !onAirPlay && av != nil {
            let at = currentTime
            stopAV()
            if mediaURL == nil, let item = current { mediaURL = client.directURL(for: item) }
            startVLC(at: at)
            showToast("Back on the phone")
        }
    }

    /// Plays through Apple's player, which hands the stream to the AirPlay device. Plex repackages the file
    /// for it (no re-encoding when the TV can play it as is).
    private func startAV(at seconds: Double) {
        guard let item = current else { return }
        isBuffering = true
        Task { @MainActor in
            await client.preferEnglishAudio(item)
            guard current?.ratingKey == item.ratingKey, av == nil else { return }
            avSession = UUID().uuidString
            guard let url = client.castURL(for: item, session: avSession) else {
                errorMessage = "Couldn't start AirPlay for this video."
                return
            }
            let player = AVPlayer(url: url)
            player.allowsExternalPlayback = true
            player.usesExternalPlaybackWhileExternalScreenIsActive = true
            let host = AVPlayerHostView(frame: videoView.bounds)
            host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.playerLayer.player = player
            host.playerLayer.videoGravity = .resizeAspect
            videoView.addSubview(host)
            av = player
            avView = host
            avPendingSeek = seconds > 1 ? seconds : nil
            avTimeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
                                                            queue: .main) { [weak self] t in
                Task { @MainActor in
                    guard let self, self.av === player, self.avPendingSeek == nil else { return }
                    let secs = t.seconds
                    if secs.isFinite && secs > 0 {
                        if abs(secs - self.lastTimeValue) > 0.01 { self.lastProgress = Date() }
                        self.lastTimeValue = secs
                        self.currentTime = secs
                    }
                }
            }
            avObservers = [
                player.observe(\.isExternalPlaybackActive, options: [.initial, .new]) { [weak self] p, _ in
                    Task { @MainActor in
                        guard let self, self.av === player else { return }
                        self.castingTo = p.isExternalPlaybackActive ? (Self.airPlayRouteName() ?? "Apple TV") : nil
                        self.updateNowPlaying()
                    }
                },
                player.observe(\.status, options: [.new]) { [weak self] p, _ in
                    Task { @MainActor in
                        guard let self, self.av === player else { return }
                        if p.status == .readyToPlay {
                            self.hasPlayedSinceStart = true
                            if let s = self.avPendingSeek {
                                player.seek(to: CMTime(seconds: s, preferredTimescale: 600)) { _ in
                                    Task { @MainActor in self.avPendingSeek = nil }
                                }
                            }
                            if self.wantsPlay && !self.heldForMotion { player.play() }
                            self.isPlaying = self.wantsPlay
                        } else if p.status == .failed {
                            self.errorMessage = "AirPlay couldn't play this video. \(p.error?.localizedDescription ?? "")"
                        }
                    }
                },
            ]
            if let item = player.currentItem {
                avObservers.append(item.observe(\.status, options: [.new]) { [weak self] it, _ in
                    Task { @MainActor in
                        guard let self, self.av === player, it.status == .failed else { return }
                        self.errorMessage = "AirPlay couldn't play this video. \(it.error?.localizedDescription ?? "")"
                    }
                })
                avEndObserver = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.av === player else { return }
                        await self.finished()
                    }
                }
            }
            lastProgress = Date()
            lastTimeValue = -1
            if wantsPlay { player.play() }
        }
    }

    private func stopAV() {
        guard let player = av else { if castDevice == nil { castingTo = nil }; return }
        if let o = avTimeObserver { player.removeTimeObserver(o) }
        avTimeObserver = nil
        avObservers.forEach { $0.invalidate() }
        avObservers = []
        if let o = avEndObserver { NotificationCenter.default.removeObserver(o) }
        avEndObserver = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        avView?.removeFromSuperview()
        avView = nil
        av = nil
        castingTo = nil
        let session = avSession
        let c = client
        Task { await c.stopCast(session: session) }
    }

    // MARK: - Cast to CarTV (DLNA)

    /// Picked a screen in the Cast sheet: whatever is playing moves there, and later videos start there.
    func castTo(_ dev: DLNADevice) {
        IceLog.info("CAST: picked \(dev.name) (\(dev.control.absoluteString))")
        castDevice = dev
        guard isActive, current != nil else { castingTo = dev.name; return }
        let at = currentTime
        restartPending = false      // a reopen on the phone may be on its way
        closeEngine()
        stopAV()
        castingTo = dev.name
        wantsPlay = true
        castRestarts = 0
        castStartRetries = 0
        castRecoveries = 0
        // Let go of the sound so the screen's app can play it.
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        startCast(at: at)
    }

    /// "Play on this iPhone": stop the screen and carry on here from the same spot.
    func castBackToPhone() {
        guard castDevice != nil else { return }
        IceLog.info("CAST: back to the phone at \(ts(currentTime))")
        endCast(stopScreen: true)
        castDevice = nil
        castingTo = nil
        guard isActive, let item = current else { return }
        if isLive {
            guard let ch = liveChannel else { return }
            errorMessage = nil
            isBuffering = true
            let list = liveList, gen = playGen
            Task {
                // Many providers allow one connection: give the screen a moment to let go of the channel.
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard gen == playGen, isActive, liveChannel == ch, castDevice == nil else { return }
                await playLive(ch, list: list)
            }
            return
        }
        let at = currentTime
        let c = client
        Task {
            await c.reportTimeline(item: item, state: "paused", timeMs: Int(at * 1000), durationMs: Int(duration * 1000))
            await play(item)
        }
    }

    private func startCast(at seconds: Double, compatible: Bool = false) {
        guard let item = current, let dev = castDevice else { return }
        castGeneration += 1
        let gen = castGeneration
        castingTo = dev.name
        castSawPlaying = false
        castCompatible = compatible
        castStartedAt = Date()
        castFailures = 0
        castPendingSeek = nil
        castSeekTries = 0
        castResumeTarget = nil
        castLastAt = -1
        castLastMove = Date()
        castStarved = false
        castLiveMoves = 0
        castLoadingSince = nil
        isBuffering = true
        hasPlayedSinceStart = false
        let title = item.type == "episode"
            ? "\(item.grandparentTitle ?? "") · \(item.title ?? "")"
            : (item.title ?? "Video")
        let c = client
        let dur = duration
        Task { @MainActor in
            var url: URL?
            var mime: String
            if isLive {
                // The screen opens the channel at the provider itself. Every second try uses the other stream format.
                castBase = 0
                castFromCache = false
                url = liveChannel.flatMap { LiveTV.shared.streamURL($0, hls: castStartRetries % 2 == 1) }
                let hls = url?.pathExtension.lowercased() == "m3u8"
                mime = hls ? "application/vnd.apple.mpegurl" : "video/mp2t"
                guard let url else { castFailed("Couldn't open this channel."); return }
                IceLog.info("CAST to \(dev.name): Live TV \(liveChannel?.name ?? "") (\(hls ? "HLS" : "plain stream")) straight from the provider")
                keepAlive.start()
                do {
                    // Many providers allow one connection: let go of the old one (phone or screen) before the new one.
                    try? await DLNA.stop(dev)
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard gen == castGeneration, castDevice == dev else { return }
                    castStartedAt = Date()
                    try await DLNA.load(dev, url: url, title: title, mime: mime, duration: 0)
                    guard gen == castGeneration else { return }
                    try await DLNA.play(dev)
                } catch {
                    guard gen == castGeneration else { return }
                    IceLog.info("CAST: \(dev.name) refused the channel: \(error.localizedDescription)")
                    // castTick hands it over again in the other format.
                }
                return
            }
            if compatible {
                await c.preferEnglishAudio(item)
                if castSession.isEmpty { castSession = UUID().uuidString }
                castBase = seconds
                url = c.compatibleStreamURL(for: item, session: castSession, offset: seconds)
                mime = "application/vnd.apple.mpegurl"
            } else {
                castBase = 0
                mime = DLNA.mime(forContainer: item.container)
                if let p = proxy, let local = await p.ensureListening() {
                    url = local
                    castFromCache = true
                    p.setHideSubtitles(!castSubtitlesOn)
                    p.setEnglishAudioOnly(true)    // the screen plays the file's default sound track, which may not be English
                } else {
                    url = c.directURL(for: item)
                    castFromCache = false
                }
            }
            if compatible { castFromCache = false }
            guard gen == castGeneration, castDevice == dev else { return }
            guard let url else { castFailed("Couldn't find the file for this video."); return }
            IceLog.info("CAST to \(dev.name): \(compatible ? "converted stream (sound to AAC)" : "original file (\(item.container ?? "?"))\(castFromCache ? " via Ice's cache" : " straight from Plex")") from \(ts(seconds))")
            keepAlive.start()
            do {
                try? await DLNA.stop(dev)       // some screens won't take a new video while one is loaded
                try await DLNA.load(dev, url: url, title: title, mime: mime, duration: dur)
                guard gen == castGeneration else { return }
                try await DLNA.play(dev)
                if !compatible && seconds > 1 {
                    // Jump to the resume spot right away, so the screen doesn't start the movie from 0:00
                    // while it's still loading. If it isn't ready yet, castTick keeps trying.
                    castPendingSeek = seconds
                    await castTrySeek(dev, gen: gen)
                }
            } catch {
                guard gen == castGeneration else { return }
                IceLog.info("CAST: \(dev.name) refused the video: \(error.localizedDescription)")
                // No converted-stream fallback: transcoding is off on the server, so it couldn't work.
                castFailed("\(dev.name) didn't take the video. \(error.localizedDescription)")
            }
        }
        castPoll?.invalidate()
        castPoll = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.castTick() }
        }
    }

    /// Every 2 s: where the screen is, and whether it's playing, paused or done.
    private func castTick() async {
        guard let dev = castDevice, isActive, !castPolling else { return }
        castPolling = true
        defer { castPolling = false }
        let gen = castGeneration
        var st: String?
        var pos: (at: Double?, length: Double?)?
        do {
            st = try await DLNA.state(dev)
            pos = try? await DLNA.position(dev)
            castFailures = 0
        } catch {
            castFailures += 1
            if castFailures == 3 {
                IceLog.info("CAST: \(dev.name) not answering: \(error.localizedDescription)")
                showToast("\(dev.name) isn't answering")
            }
        }
        guard gen == castGeneration, isActive, let st else { return }

        // Right after resuming, the screen can still report a spot near 0:00 for a moment: don't take
        // that as where you are (it would save your place as the start of the movie).
        if let target = castResumeTarget, let at = pos?.at, at + 20 >= target { castResumeTarget = nil }
        let notThereYet = castResumeTarget.map { t in (pos?.at ?? 0) + 20 < t } ?? false
        if let at = pos?.at, at > 0, castPendingSeek == nil, !notThereYet {
            let t = castBase + at
            if abs(t - lastTimeValue) > 0.01 { lastProgress = Date() }
            lastTimeValue = t
            currentTime = t
        }
        if duration <= 0, !isLive, let len = pos?.length, len > 0, !castCompatible { duration = len }
        if isLive, castSawPlaying, castLiveStuck(at: pos?.at, state: st) { return }
        if castFromCache, castSawPlaying, await castRecoverIfDry(dev, at: pos?.at, state: st) { return }

        switch st {
        case "PLAYING":
            if !castSawPlaying {
                castSawPlaying = true
                if castRestarts > 0 && castRestarts < 3 { castRestarts = 0 }
                hasPlayedSinceStart = true
                IceLog.info("CAST: \(dev.name) is playing")
            }
            if castPendingSeek != nil {
                await castTrySeek(dev, gen: gen)
            } else if !castCompatible, castSeekTries > 0, castSeekTries < 4, let target = castResumeTarget,
                      let at = pos?.at, at + 20 < target {
                // Took the seek but is still near the start: send it again.
                IceLog.info("CAST: \(dev.name) is at \(ts(at)), not \(ts(target)); jumping again")
                castPendingSeek = target
                await castTrySeek(dev, gen: gen)
            }
            isBuffering = false
            wantsPlay = true
            isPlaying = true
        case "PAUSED_PLAYBACK":
            isBuffering = false
            wantsPlay = false
            isPlaying = false
        case "TRANSITIONING":
            isBuffering = true
            if castPendingSeek != nil { await castTrySeek(dev, gen: gen) }
        case "STOPPED", "NO_MEDIA_PRESENT":
            if castSawPlaying {
                isBuffering = false
                if duration > 0 && currentTime >= duration - 30 {
                    IceLog.info("CAST: finished on \(dev.name)")
                    await finished()
                    return
                }
                if wantsPlay && castRestarts < 3 {
                    // Stopped on its own mid-movie (e.g. it lost the cache while iOS had Ice asleep):
                    // give it the video again at the same spot. After two tries, go straight to Plex.
                    castRestarts += 1
                    if castRestarts >= 3, let p = proxy {
                        proxy = nil
                        DispatchQueue.global(qos: .utility).async { p.stop() }
                    }
                    IceLog.info("CAST: \(dev.name) stopped at \(ts(currentTime)); handing it the video again (try \(castRestarts))")
                    startCast(at: currentTime, compatible: castCompatible)
                    return
                }
                if wantsPlay { IceLog.info("CAST: stopped on \(dev.name) at \(ts(currentTime))") }
                wantsPlay = false
                isPlaying = false
            }
        default:
            break
        }

        // Never got going: hand it the file once more (often Plex was just slow to answer), then give up. No
        // converted-stream fallback: transcoding is off on the server, so it couldn't work.
        let waited = Date().timeIntervalSince(castStartedAt)
        // (Dec 15: the next episode's download stalled at the start; handing it over after 10 s instead of 25
        // gets it going before it looks dead.)
        if !castSawPlaying && (waited > 60 || (waited > 10 && st != "TRANSITIONING")) {
            if castStartRetries < 2 {
                castStartRetries += 1
                IceLog.info("CAST: \(dev.name) didn't start the file (state \(st)); handing it over once more")
                showToast("Trying again…")
                startCast(at: currentTime)
            } else {
                if isLive { Task { try? await DLNA.stop(dev) } }
                castFailed(isLive ? "\(dev.name) couldn't play this channel. It may be off the air, or the provider is busy." : "\(dev.name) couldn't play this video. Plex may not be answering, or CarTV can't play this file.")
            }
        }
    }

    /// Live TV on the screen: loading for 20 s, or a clock that did run and has stood still for 20 s, means it lost the
    /// channel. Open it again (at live). Returns true when it did.
    private func castLiveStuck(at: Double?, state st: String) -> Bool {
        let now = Date()
        if let at, abs(at - castLastAt) > 0.5 {
            castLiveMoves += 1
            castLastAt = at
            castLastMove = now
            if castLiveMoves > 10 { castRecoveries = 0 }
        }
        if st != "TRANSITIONING" { castLoadingSince = nil } else if castLoadingSince == nil { castLoadingSince = now }
        let loading = castLoadingSince.map { now.timeIntervalSince($0) > 20 } ?? false
        // Some screens give no clock for live channels: only judge one that has been running.
        let frozen = st == "PLAYING" && castLiveMoves > 2 && now.timeIntervalSince(castLastMove) > 20
        guard wantsPlay, loading || frozen, castRecoveries < 6 else { return false }
        castRecoveries += 1
        IceLog.info("CAST: Live TV \(loading ? "stuck loading" : "frozen") on the screen; opening it again (\(castRecoveries))")
        castStartRetries = 0
        startCast(at: 0)
        return true
    }
    private var castLiveMoves = 0
    private var castLoadingSince: Date?

    private var castSubtitlesKey: String?

    /// Casting: show or hide the file's subtitles on the screen. Hands the video over again at the same
    /// spot (the screen reads the track list only when it opens the video).
    func setCastSubtitles(_ on: Bool) {
        guard castDevice != nil, on != castSubtitlesOn else { return }
        castSubtitlesOn = on
        castSubtitlesKey = current?.ratingKey.value
        IceLog.info("CAST: subtitles \(on ? "available" : "hidden") on the screen; handing it the video again at \(ts(currentTime))")
        wantsPlay = true
        startCast(at: currentTime)
    }

    /// Casting from Ice's cache through a dead zone: when the screen runs out it may give up on the
    /// connection (and sit paused or "loading" forever). Once there's video loaded again, hand it over again
    /// at the same spot. Returns true when it did.
    private func castRecoverIfDry(_ dev: DLNADevice, at: Double?, state st: String) async -> Bool {
        if let at, abs(at - castLastAt) > 0.5 { castLastAt = at; castLastMove = Date() }
        let stuckFor = Date().timeIntervalSince(castLastMove)
        let loaded = proxy?.secondsLoaded(at: currentTime, duration: duration) ?? 0
        if loaded < 3 && stuckFor > 2 && (wantsPlay || castStarved) {
            if !castStarved { IceLog.info("CAST: \(dev.name) ran out of loaded video at \(ts(currentTime)) (state \(st))") }
            castStarved = true
            isBuffering = true
            waitingForSignal = offline
            return false
        }
        // Wanted playing (or ran dry) but hasn't moved, and there's video again: give it the video again.
        guard (castStarved || wantsPlay), stuckFor > 8, loaded >= 15, castRecoveries < 6,
              st != "PLAYING" || stuckFor > 12 else { return false }
        castRecoveries += 1
        castStarved = false
        IceLog.info("CAST: \(dev.name) stuck at \(ts(currentTime)) (state \(st)) with \(Int(loaded)) s loaded; handing it the video again (\(castRecoveries))")
        wantsPlay = true
        startCast(at: currentTime)
        return true
    }

    /// Where the screen should be after resuming (cleared once it gets there or the video changes).
    private var castResumeTarget: Double?

    /// Sends the pending resume-spot seek. Kept pending (tried again next tick) if the screen isn't ready.
    private func castTrySeek(_ dev: DLNADevice, gen: Int) async {
        guard let s = castPendingSeek, castSeekTries < 8 else { castPendingSeek = nil; return }
        castSeekTries += 1
        do {
            try await DLNA.seek(dev, to: s)
            guard gen == castGeneration else { return }
            IceLog.info("CAST: jumped \(dev.name) to \(ts(s))")
            castPendingSeek = nil
            castResumeTarget = s
            currentTime = s
        } catch {
            IceLog.info("CAST: seek to \(ts(s)) not taken yet (try \(castSeekTries)): \(error.localizedDescription)")
        }
    }

    private func castSeek(to t: Double) {
        guard let dev = castDevice else { return }
        castResumeTarget = nil      // you picked a new spot: follow the screen from here
        castSeekTries = 0
        currentTime = t
        lastTimeValue = t
        lastProgress = Date()
        if !castSawPlaying {
            castPendingSeek = castCompatible ? nil : t
            if castCompatible { startCast(at: t, compatible: true) }
            return
        }
        if castCompatible {
            // The converted stream only covers from where it started: start it again at the new spot.
            startCast(at: t, compatible: true)
        } else {
            Task { do { try await DLNA.seek(dev, to: t) } catch { IceLog.info("CAST: seek refused: \(error.localizedDescription)") } }
        }
        reportNow()
    }

    /// The video never started: ask Plex for it again (1 KB) to say why, instead of a guess.
    private func explainFailure(_ item: PlexItem) async {
        if Downloads.shared.localFile(item.ratingKey.value) != nil {
            errorMessage = "This downloaded video couldn't be played. The file on the phone may be damaged."
            return
        }
        guard let key = item.firstPart?.key else { return }
        do {
            let code = try await client.probePart(key)
            guard current?.ratingKey == item.ratingKey || current == nil else { return }
            IceLog.info("Never started: Plex answers \(code) for the file")
            switch code {
            case 200, 206:
                errorMessage = "Your server is reachable but isn't sending this video. The file may be damaged."
                errorFix = .replace(item)
            case 404:
                errorMessage = "This video's file is missing on the server. (If every video says this, the server's storage is down.)"
            case 503:
                errorMessage = "Plex refused to send this video (503)."
                errorFix = .replace(item)
            default:
                errorMessage = "Plex answered \(code) for this video instead of sending it."
                errorFix = .replace(item)
            }
        } catch {
            IceLog.info("Never started: can't reach the server (\(error.localizedDescription))")
            errorMessage = "Can't reach your Plex server. Check the connection (WireGuard) and try again."
        }
    }

    /// Error screen: remove the version whose file is gone from Plex, then play again.
    func removeDeadCopy() async {
        guard case .removeDeadCopy(let item, let ids, let fromStart)? = errorFix else { return }
        errorFix = nil
        errorMessage = nil
        do {
            for id in ids {
                try await client.deleteVersion(itemKey: item.ratingKey.value, mediaID: id)
                IceLog.info("Removed the deleted copy (media \(id)) of \(item.displayTitle) from Plex")
            }
            await play(item, fromStart: fromStart)
        } catch {
            errorMessage = "Couldn't remove it from Plex: \(error.localizedDescription)"
        }
    }

    private func castFailed(_ message: String) {
        IceLog.info("CAST failed: \(message)")
        castPoll?.invalidate()
        castPoll = nil
        isBuffering = false
        isPlaying = false
        wantsPlay = false
        errorMessage = message
    }

    /// Stop talking to the screen for this video (and stop the screen too when the player is closed).
    private func endCast(stopScreen: Bool) {
        keepAlive.stop()
        proxy?.setEnglishAudioOnly(false)
        castPoll?.invalidate()
        castPoll = nil
        castGeneration += 1
        castPendingSeek = nil
        if stopScreen, let dev = castDevice { Task { try? await DLNA.stop(dev) } }
        if !castSession.isEmpty {
            let s = castSession
            castSession = ""
            let c = client
            Task { await c.stopCast(session: s) }
        }
    }

    static func currentOutputName() -> String {
        AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? "iPhone"
    }

    // MARK: - Online subtitles

    static var subtitleSearchLanguage: String {
        get { UserDefaults.standard.string(forKey: "subSearchLang") ?? String((Locale.preferredLanguages.first ?? "en").prefix(2)) }
        set { UserDefaults.standard.set(newValue, forKey: "subSearchLang") }
    }

    /// Has the server download that subtitle, then switches to it once it shows up with the video.
    func downloadSubtitle(_ sub: OnlineSubtitle) {
        guard let item = current, let streamKey = sub.key else { return }
        let key = item.ratingKey.value
        let c = client
        showToast("Downloading subtitles…")
        Task {
            do {
                let before = Set((try? await c.details(key))?.firstPart?.Stream?.compactMap { $0.isExternalSubtitle ? $0.key : nil } ?? [])
                try await c.downloadSubtitle(key, streamKey: streamKey)
                var found: PlexStream?
                for _ in 0..<20 {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    let streams = (try? await c.details(key))?.firstPart?.Stream ?? []
                    if let s = streams.last(where: { $0.isExternalSubtitle && !before.contains($0.key ?? "") }) { found = s; break }
                }
                guard current?.ratingKey.value == key else { return }
                guard let s = found, let k = s.key else {
                    showToast("The server didn't get those subtitles. Try another one.")
                    return
                }
                guard let file = await c.localSubtitle(k), current?.ratingKey.value == key else {
                    if current?.ratingKey.value == key {
                        showToast("The server has them but won't send them right now. Try again in a moment.")
                    }
                    return
                }
                pickedSubtitle = Self.subtitleLoading
                vlc?.addSubtitle(file, select: true)
                rememberSubtitleWhenLoaded()
                objectWillChange.send()
                showToast("Subtitles: \(sub.name)")
            } catch {
                if current?.ratingKey.value == key { showToast("Couldn't download: \(error.localizedDescription)") }
            }
        }
    }

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if !Task.isCancelled { self?.toast = nil }
        }
    }

    private func nextEpisode(after item: PlexItem) async -> PlexItem? {
        guard item.type == "episode", let showKey = item.grandparentRatingKey?.value,
              let all = try? await client.children(of: showKey) else { return nil }
        // children(of: show) returns seasons; walk them in order to find the following episode.
        var foundCurrent = false
        for season in all where season.type == "season" {
            guard let eps = try? await client.children(of: season.ratingKey.value) else { continue }
            for ep in eps {
                if foundCurrent { return ep }
                if ep.ratingKey == item.ratingKey { foundCurrent = true }
            }
        }
        return nil
    }

    // MARK: - Lock screen / steering wheel controls

    static var wheelTest: Bool { UserDefaults.standard.bool(forKey: "wheelTest") }

    /// Writes one wheel/lock-screen signal to the log while the steering wheel test is on.
    private func logRemote(_ name: String, _ detail: String = "") {
        guard Self.wheelTest else { return }
        IceLog.info("WHEEL: \(name)\(detail.isEmpty ? "" : " (" + detail + ")")")
    }

    /// Normal: lock screen and wheel get back/forward 10 s (track buttons off, or iOS shows those instead).
    /// Wheel test: every command is on so whatever the car can send shows up in the log.
    func applyRemoteMode() {
        let c = MPRemoteCommandCenter.shared()
        let test = Self.wheelTest
        c.nextTrackCommand.isEnabled = test
        c.previousTrackCommand.isEnabled = test
        c.skipForwardCommand.isEnabled = true
        c.skipBackwardCommand.isEnabled = true
        for cmd in [c.seekForwardCommand, c.seekBackwardCommand, c.stopCommand, c.changePlaybackRateCommand,
                    c.changeRepeatModeCommand, c.changeShuffleModeCommand, c.likeCommand, c.dislikeCommand,
                    c.bookmarkCommand, c.enableLanguageOptionCommand, c.disableLanguageOptionCommand, c.ratingCommand] {
            cmd.isEnabled = test
        }
        if test { IceLog.info("WHEEL: test on — press and hold each steering wheel button once") }
    }

    private func setupRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.logRemote("play")
                if self?.wantsPlay == false { self?.togglePlayPause() }
            }
            return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.logRemote("pause")
                if self?.wantsPlay == true { self?.togglePlayPause() }
            }
            return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.logRemote("play/pause")
                self?.togglePlayPause()
            }
            return .success
        }
        c.skipForwardCommand.preferredIntervals = [10]
        c.skipForwardCommand.addTarget { [weak self] e in
            let n = (e as? MPSkipIntervalCommandEvent)?.interval ?? 10
            Task { @MainActor in
                self?.logRemote("skip forward", "\(Int(n)) s")
                self?.skip(10)
            }
            return .success
        }
        c.skipBackwardCommand.preferredIntervals = [10]
        c.skipBackwardCommand.addTarget { [weak self] e in
            let n = (e as? MPSkipIntervalCommandEvent)?.interval ?? 10
            Task { @MainActor in
                self?.logRemote("skip back", "\(Int(n)) s")
                self?.skip(-10)
            }
            return .success
        }
        // Episode buttons: off normally (see applyRemoteMode). In the test they only log.
        c.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.logRemote("next track")
                if !PlaybackManager.wheelTest { self?.playNext() }
            }
            return .success
        }
        c.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.logRemote("previous track")
                if !PlaybackManager.wheelTest { self?.previous() }
            }
            return .success
        }
        // Holding a button (if the car sends it): only logged for now.
        c.seekForwardCommand.addTarget { [weak self] e in
            let t = (e as? MPSeekCommandEvent)?.type == .beginSeeking ? "hold starts" : "hold ends"
            Task { @MainActor in self?.logRemote("seek forward", t) }
            return .success
        }
        c.seekBackwardCommand.addTarget { [weak self] e in
            let t = (e as? MPSeekCommandEvent)?.type == .beginSeeking ? "hold starts" : "hold ends"
            Task { @MainActor in self?.logRemote("seek back", t) }
            return .success
        }
        let simple: [(MPRemoteCommand, String)] = [
            (c.stopCommand, "stop"), (c.changeRepeatModeCommand, "repeat"), (c.changeShuffleModeCommand, "shuffle"),
            (c.likeCommand, "like"), (c.dislikeCommand, "dislike"), (c.bookmarkCommand, "bookmark"),
            (c.enableLanguageOptionCommand, "language on"), (c.disableLanguageOptionCommand, "language off"),
            (c.ratingCommand, "rating"),
        ]
        for (cmd, name) in simple {
            cmd.addTarget { [weak self] _ in
                Task { @MainActor in self?.logRemote(name) }
                return .success
            }
        }
        c.changePlaybackRateCommand.supportedPlaybackRates = [0.5, 1.0, 1.5, 2.0]
        c.changePlaybackRateCommand.addTarget { [weak self] e in
            let r = (e as? MPChangePlaybackRateCommandEvent)?.playbackRate ?? 0
            Task { @MainActor in self?.logRemote("speed", "\(r)") }
            return .success
        }
        c.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in
                self?.logRemote("jump to", "\(Int(e.positionTime)) s")
                self?.seek(to: e.positionTime)
            }
            return .success
        }
        applyRemoteMode()
    }

    private func updateNowPlaying() {
        vlc?.refreshPiP()
        guard let item = current else { return }
        if isLive {
            var info: [String: Any] = [
                MPMediaItemPropertyTitle: item.title ?? "Live TV",
                MPNowPlayingInfoPropertyIsLiveStream: true,
                MPNowPlayingInfoPropertyPlaybackRate: wantsPlay ? 1.0 : 0.0,
                MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            ]
            if !liveLine.isEmpty { info[MPMediaItemPropertyArtist] = liveLine }
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: item.type == "episode" ? (item.title ?? "") : item.displayTitle,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyPlaybackRate: wantsPlay ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
        ]
        if item.type == "episode" { info[MPMediaItemPropertyArtist] = item.displayTitle + " · " + (item.displaySubtitle ?? "") }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - Pause when moving (car screen only)

    private func updateMotionMonitoring() {
        if carScreenActive && state.pauseWhenMoving {
            if location.authorizationStatus == .notDetermined {
                location.requestWhenInUseAuthorization()
            }
            location.desiredAccuracy = kCLLocationAccuracyBest
            location.startUpdatingLocation()
        } else {
            location.stopUpdatingLocation()
            heldForMotion = false
        }
    }

    fileprivate func speedChanged(_ metersPerSecond: Double) {
        // About 7 mph. Speed is -1 when unknown, which counts as stopped.
        let moving = metersPerSecond > 3
        if moving && !heldForMotion {
            heldForMotion = true
            wantsPlay = false
            isPlaying = false
            vlc?.pause()
        } else if !moving && heldForMotion {
            heldForMotion = false
        }
    }
}

/// The small window's buttons (called on the main thread).
extension PlaybackManager: VideoEngineRemote {
    nonisolated var pipPlaying: Bool { MainActor.assumeIsolated { wantsPlay } }
    nonisolated var pipTime: Double { MainActor.assumeIsolated { currentTime } }
    nonisolated var pipLength: Double { MainActor.assumeIsolated { isLive ? 0 : duration } }
    nonisolated func pipSetPlaying(_ on: Bool) {
        MainActor.assumeIsolated { if wantsPlay != on { togglePlayPause() } }
    }
    nonisolated func pipSkip(_ seconds: Double) {
        MainActor.assumeIsolated { if !isLive { skip(seconds) } }
    }
}

extension PlaybackManager: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let speed = locations.last?.speed else { return }
        Task { @MainActor in self.speedChanged(speed) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in self.updateMotionMonitoring() }
    }
}


/// A view whose layer is Apple's video layer (shows the picture when AirPlay is sending sound only).
final class AVPlayerHostView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}


/// Keeps Ice running in the background while it feeds a cast screen from its cache (the screen's app is
/// in front, so iOS would otherwise put Ice to sleep and the video would stop). Uses coarse location
/// updates, which iOS lets run in the background; nothing is done with the location.
final class KeepAlive: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var running = false
    private var wanted = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = CLLocationDistanceMax
        manager.pausesLocationUpdatesAutomatically = false
    }

    func start() {
        wanted = true
        guard !running else { return }
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
        guard manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways else {
            IceLog.info("Keep-awake: no location permission, so iOS may put Ice to sleep while casting")
            return
        }
        running = true
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.startUpdatingLocation()
        IceLog.info("Keep-awake: on (location) while casting")
    }

    func stop() {
        wanted = false
        guard running else { return }
        running = false
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        IceLog.info("Keep-awake: off")
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        // Just allowed: turn on now if a cast is running.
        if wanted && !running { DispatchQueue.main.async { if self.wanted { self.start() } } }
    }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {}
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
