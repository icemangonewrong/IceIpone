import AVKit
import UIKit
#if VLC4
import VLCKit
#else
import VLCKitSPM
#endif

/// The one place that talks to VLC. Two versions of VLC sit behind the same functions:
/// - VLC4 (Ice.ipa, iOS 15+): has picture in picture.
/// - VLC 3 (Ice-CarPlay.ipa, iOS 14): what Ice always used.
/// One engine plays one video, once; opening again means a new engine. Use from the main thread only.
final class VideoEngine: NSObject {
    enum State { case idle, playing, ended, failed }

    /// Called on the main thread; never after close().
    var onState: ((State) -> Void)?
    /// Seconds into the video. Only moves when the picture really moves (a stall must show as a stall).
    var onTime: ((Double) -> Void)?
    /// Picture in picture is ready to use for this video (VLC 4 only).
    var onPiPReady: (() -> Void)?
    var onPiPChange: ((Bool) -> Void)?
    /// What the small window's buttons do and show (VLC 4 only).
    weak var remote: VideoEngineRemote? { didSet { refreshPiP() } }

    private let player = VLCMediaPlayer()
    private(set) var state: State = .idle
    private var closed = false

    static var hasPiP: Bool {
        #if VLC4
        return true
        #else
        return false
        #endif
    }

    #if VLC4
    private var screen: PiPScreen?
    private weak var pip: VLCPictureInPictureWindowControlling?
    private var poll: Timer?
    private var numbers: [String: Int32] = [:]      // VLC 4 names tracks "audio/1"; the rest of Ice uses numbers
    private var seekTarget: Double?
    private var seekUntil = Date.distantPast
    private var startAt: Double?
    // Subtitles only when asked for: VLC 4 switches on tracks the file marks as default.
    private var wantSubtitle: Int32 = -1
    private var subtitlesBefore: Set<String>?       // an added file is on its way: select what's new
    // Proof that something really plays (see readTime).
    private var played = 0
    private var playedAt = Date()
    private var goodTime = 0.0                      // the spot when something last played
    private var paused = false
    private var told: (Bool, Bool)?
    private var isLive = false
    #endif

    init(url: URL, options given: [String], startAt: Double, live: Bool = false, view: UIView, autoPiP: Bool) {
        super.init()
        var options = given
        #if VLC4
        // VLC 4's start-time makes the video count from 0 at that spot (no going back before it): jump there instead.
        self.startAt = startAt > 1 ? startAt : nil
        isLive = live
        let media = VLCMedia(url: url)!
        let s = PiPScreen(view: view, auto: autoPiP)
        s.engine = self
        screen = s
        player.drawable = s
        // VLC 4's own timer keeps counting while the picture is frozen; read the real spot instead.
        player.timeChangeUpdateInterval = 86_400
        player.minimalTimePeriod = 200_000
        NotificationCenter.default.addObserver(self, selector: #selector(leaving), name: UIApplication.willResignActiveNotification, object: nil)
        #else
        if startAt > 1 { options.append(":start-time=\(Int(startAt))") }
        let media = VLCMedia(url: url)
        player.drawable = view
        #endif
        for o in options { media.addOption(o) }
        player.media = media
        player.delegate = self
    }

    func play() {
        player.play()
        #if VLC4
        paused = false
        playedAt = Date()
        guard poll == nil, !closed else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.readTime() }
        RunLoop.main.add(t, forMode: .common)
        poll = t
        #endif
    }

    func pause() {
        player.pause()
        #if VLC4
        paused = true
        #endif
    }

    /// Done with this video for good.
    func close() {
        guard !closed else { return }
        closed = true
        onState = nil
        onTime = nil
        onPiPReady = nil
        onPiPChange = nil
        player.delegate = nil
        #if VLC4
        poll?.invalidate()
        poll = nil
        pip?.stateChangeEventHandler = nil
        pip?.stopPictureInPicture()
        pip = nil
        #endif
        player.stop()
    }

    var videoSize: CGSize { player.videoSize }

    /// Length in seconds, 0 if unknown.
    var length: Double {
        let ms = player.media?.length.intValue ?? 0
        return ms > 0 ? Double(ms) / 1000 : 0
    }

    func seek(to seconds: Double) {
        #if VLC4
        goodTime = seconds
        playedAt = Date()
        seekTarget = seconds
        seekUntil = Date().addingTimeInterval(1.5)
        #endif
        player.time = VLCTime(int: Int32(seconds * 1000))
    }

    /// Later (+) or earlier (-) than the picture, in milliseconds.
    func setAudioDelay(ms: Int) { player.currentAudioPlaybackDelay = ms * 1000 }
    func setSubtitleDelay(ms: Int) { player.currentVideoSubTitleDelay = ms * 1000 }

    func addSubtitle(_ url: URL, select: Bool) {
        #if VLC4
        if select { subtitlesBefore = Set(player.textTracks.map(\.trackId)) }
        #endif
        _ = player.addPlaybackSlave(url, type: .subtitle, enforce: select)
    }

    // MARK: - Tracks (number, name); -1 = off

    #if VLC4
    private func number(_ t: VLCMediaPlayer.Track) -> Int32 {
        if let n = numbers[t.trackId] { return n }
        let n = Int32(numbers.count)
        numbers[t.trackId] = n
        return n
    }

    private func list(_ tracks: [VLCMediaPlayer.Track]) -> [(Int32, String)] {
        guard !tracks.isEmpty else { return [] }
        return [(-1, "Disable")] + tracks.enumerated().map { i, t in
            var name = t.trackName.isEmpty ? "Track \(i + 1)" : t.trackName
            // The language spelled out, as VLC 3 did ("English 5.1 - [English]"): Ice looks for "English" in it.
            if let l = t.language, !l.isEmpty {
                let full = Locale(identifier: "en").localizedString(forLanguageCode: l) ?? l
                if !name.lowercased().contains(full.lowercased()) { name += " - [\(full)]" }
            }
            return (number(t), name)
        }
    }

    private func selected(_ tracks: [VLCMediaPlayer.Track]) -> Int32 {
        tracks.first { $0.isSelected }.map(number) ?? -1
    }

    var audioTracks: [(Int32, String)] { list(player.audioTracks) }
    var subtitleTracks: [(Int32, String)] { list(player.textTracks) }
    var audioTrack: Int32 {
        get { selected(player.audioTracks) }
        set {
            if newValue < 0 { player.deselectAllAudioTracks(); return }
            player.audioTracks.first { number($0) == newValue }?.isSelectedExclusively = true
        }
    }
    var subtitleTrack: Int32 {
        get { selected(player.textTracks) }
        set {
            wantSubtitle = newValue
            subtitlesBefore = nil
            if newValue < 0 { player.deselectAllTextTracks(); return }
            player.textTracks.first { number($0) == newValue }?.isSelectedExclusively = true
        }
    }
    #else
    private func list(_ indexes: [Any]?, _ names: [Any]?) -> [(Int32, String)] {
        guard let indexes, let names else { return [] }
        return zip(indexes, names).compactMap { idx, name in
            guard let n = idx as? NSNumber else { return nil }
            return (n.int32Value, (name as? String) ?? "Track \(n.intValue)")
        }
    }

    var audioTracks: [(Int32, String)] { list(player.audioTrackIndexes, player.audioTrackNames) }
    var subtitleTracks: [(Int32, String)] { list(player.videoSubTitlesIndexes, player.videoSubTitlesNames) }
    var audioTrack: Int32 {
        get { player.currentAudioTrackIndex }
        set { player.currentAudioTrackIndex = newValue }
    }
    var subtitleTrack: Int32 {
        get { player.currentVideoSubTitleIndex }
        set { player.currentVideoSubTitleIndex = newValue }
    }
    #endif

    // MARK: - Picture in picture

    func startPiP() {
        #if VLC4
        pip?.startPictureInPicture()
        #endif
    }

    /// iOS's own view of the small window, for the log.
    var pipStatus: String {
        #if VLC4
        guard let c = (pip as? NSObject)?.value(forKey: "avPipController") as? AVPictureInPictureController else { return "no controller" }
        return "possible \(c.isPictureInPicturePossible), on \(c.isPictureInPictureActive), suspended \(c.isPictureInPictureSuspended), auto \(c.canStartPictureInPictureAutomaticallyFromInline)"
        #else
        return "not in this build"
        #endif
    }

    func stopPiP() {
        #if VLC4
        pip?.stopPictureInPicture()
        #endif
    }

    /// Play/pause, the spot or the length changed: the small window should show it.
    func refreshPiP() {
        #if VLC4
        updateScreen()
        pip?.invalidatePlaybackState()
        #endif
    }

    /// VLC 3 often never says "playing" when a video starts (it was still "buffering" by the time it was asked), so
    /// the first time the picture moves counts as that too.
    private var firstTime: Double?
    private func moved(to t: Double) {
        if state == .idle {
            if let f = firstTime { if t > f { report(.playing) } } else { firstTime = t }
        }
        onTime?(t)
    }

    private func report(_ s: State) {
        guard !closed else { return }
        state = s
        onState?(s)
        if s == .playing { refreshPiP() }
    }

    #if VLC4
    private func checkSubtitles() {
        let tracks = player.textTracks
        if let before = subtitlesBefore {
            guard let new = tracks.first(where: { !before.contains($0.trackId) }) else { return }
            subtitlesBefore = nil
            wantSubtitle = number(new)
            new.isSelectedExclusively = true
        } else if wantSubtitle < 0, tracks.contains(where: \.isSelected) {
            player.deselectAllTextTracks()
        }
    }

    private func readTime() {
        guard !closed else { return }
        checkSubtitles()
        // VLC 4's clock follows the sound output, which runs on while nothing comes in. Only believe it while
        // pictures or sound are really being played.
        if let st = player.media?.statistics {
            // (VLCKit can hand back unset memory before there are numbers: never trap on them.)
            let n = Int(truncatingIfNeeded: st.displayedPictures) &+ Int(truncatingIfNeeded: st.playedAudioBuffers)
            let quiet = Date().timeIntervalSince(playedAt)
            if n != played {
                played = n
                playedAt = Date()
                if quiet > 2, state == .playing, !paused, !isLive, goodTime > 0, seekTarget == nil {
                    // Data is back after a dry spell. VLC 4 would carry on where its clock ran to: go back to the spot.
                    seek(to: goodTime)
                    return
                }
            }
            if state == .playing, !paused, Date().timeIntervalSince(playedAt) > 1.5 { return }
            if playedAt.timeIntervalSinceNow > -0.3, let ms = player.time.value?.doubleValue, seekTarget == nil { goodTime = ms / 1000 }
        }
        guard let ms = player.time.value?.doubleValue, ms > 0 else { return }
        let t = ms / 1000
        if let target = seekTarget {
            // Just after a jump VLC still gives the old spot for a moment.
            if abs(t - target) > 3, Date() < seekUntil { return }
            seekTarget = nil
        }
        moved(to: t)
        updateScreen()
    }

    private func updateScreen() {
        guard let remote else { return }
        screen?.set(playing: remote.pipPlaying, time: remote.pipTime, length: remote.pipLength)
        // iOS keeps the answer from the last time it asked. With an old "not playing" the small window doesn't open
        // by itself when you leave Ice, so have it ask again whenever this changes.
        let now = (remote.pipPlaying, remote.pipLength > 0)
        if pip != nil, told == nil || told! != now {
            told = now
            pip?.invalidatePlaybackState()
        }
    }

    /// Ice is about to leave the screen: the last chance for iOS to hear that the video plays.
    @objc private func leaving() { refreshPiP() }

    fileprivate func pipIsReady(_ c: VLCPictureInPictureWindowControlling) {
        guard !closed else { return }
        pip = c
        c.stateChangeEventHandler = { [weak self] on in
            DispatchQueue.main.async { self?.onPiPChange?(on) }
        }
        refreshPiP()
        onPiPReady?()
    }
    #endif
}

/// What picture in picture's own buttons need from the player.
protocol VideoEngineRemote: AnyObject {
    var pipPlaying: Bool { get }
    var pipTime: Double { get }
    /// 0 = live.
    var pipLength: Double { get }
    func pipSetPlaying(_ on: Bool)
    func pipSkip(_ seconds: Double)
}

#if VLC4
extension VideoEngine: VLCMediaPlayerDelegate {
    func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed else { return }
            switch newState {
            case .opening, .playing:
                if let at = self.startAt { self.startAt = nil; self.seek(to: at) }
                if newState == .playing { self.playedAt = Date(); self.report(.playing) }
            case .stopped: if self.state != .failed, self.state != .idle { self.report(.ended) }
            case .error: self.report(.failed)
            default: break
            }
        }
    }
}

/// What VLC draws on. It puts its picture into Ice's shared video view and hands back the picture-in-picture control.
private final class PiPScreen: NSObject, VLCDrawable, VLCPictureInPictureDrawable, VLCPictureInPictureMediaControlling {
    private let view: UIView
    private let auto: Bool
    weak var engine: VideoEngine?

    init(view: UIView, auto: Bool) {
        self.view = view
        self.auto = auto
    }

    func addSubview(_ v: UIView) {
        let add = { [view] in
            v.frame = view.bounds
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(v)
        }
        if Thread.isMainThread { add() } else { DispatchQueue.main.async(execute: add) }
    }

    func bounds() -> CGRect { view.bounds }

    func mediaController() -> VLCPictureInPictureMediaControlling { self }

    func pictureInPictureReady() -> ((VLCPictureInPictureWindowControlling?) -> Void)? {
        { [weak self] c in
            guard let c else { return }
            DispatchQueue.main.async { self?.engine?.pipIsReady(c) }
        }
    }

    /// Whether the small window opens by itself when you leave Ice while a video plays.
    @objc func canStartPictureInPictureAutomaticallyFromInline() -> Bool { auto }

    private var remote: VideoEngineRemote? { engine?.remote }
    func play() { DispatchQueue.main.async { self.remote?.pipSetPlaying(true) } }
    func pause() { DispatchQueue.main.async { self.remote?.pipSetPlaying(false) } }
    func seek(by offset: Int64, completion: (() -> Void)!) {
        DispatchQueue.main.async {
            self.remote?.pipSkip(Double(offset) / 1000)
            completion?()
        }
    }

    // VLC may ask from its own threads, so it gets the last known values (refreshed 4 times a second).
    private let lock = NSLock()
    private var known: (playing: Bool, time: Int64, length: Int64) = (false, 0, 0)
    func set(playing: Bool, time: Double, length: Double) {
        lock.lock(); known = (playing, Int64(time * 1000), Int64(length * 1000)); lock.unlock()
    }
    private var now: (playing: Bool, time: Int64, length: Int64) { lock.lock(); defer { lock.unlock() }; return known }
    func mediaLength() -> Int64 { now.length }
    func mediaTime() -> Int64 { now.time }
    func isMediaSeekable() -> Bool { now.length > 0 }
    func isMediaPlaying() -> Bool { now.playing }
}
#else
extension VideoEngine: VLCMediaPlayerDelegate {
    func mediaPlayerStateChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed else { return }
            switch self.player.state {
            case .playing: self.report(.playing)
            case .ended: self.report(.ended)
            case .error: self.report(.failed)
            default: break
            }
        }
    }

    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed, let ms = self.player.time.value?.doubleValue, ms > 0 else { return }
            self.moved(to: ms / 1000)
        }
    }
}
#endif
