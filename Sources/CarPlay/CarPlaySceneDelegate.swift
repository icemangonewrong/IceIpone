import UIKit
import SwiftUI
import CarPlay
import AVFoundation
import Combine

/// CarPlay screen. Only appears in the car when the app is installed with a CarPlay
/// entitlement (the jailbreak/TrollStore build). With a normal sideload it never runs.
///
/// It registers as a navigation-style app, which is the only kind that gets a raw
/// drawing window on the car display. The video is drawn in that window, and
/// browsing uses CarPlay's built-in list screens.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var interfaceController: CPInterfaceController?
    private var carWindow: CPWindow?
    private var mapTemplate: CPMapTemplate?
    private var playPauseButton: CPMapButton?
    private var playPauseBarButton: CPBarButton?
    private weak var carVideo: CarVideoViewController?
    private var idleBar: ([CPBarButton], [CPBarButton]) = ([], [])
    private var playingBar: ([CPBarButton], [CPBarButton]) = ([], [])

    static func symbol(_ name: String) -> UIImage {
        let cfg = UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)
        return (UIImage(systemName: name, withConfiguration: cfg) ?? UIImage()).withRenderingMode(.alwaysTemplate)
    }
    private var cancellables = Set<AnyCancellable>()

    private var app: AppState { AppState.shared }
    private var playback: PlaybackManager { PlaybackManager.shared }

    // MARK: - Connect / disconnect

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController,
                                  to window: CPWindow) {
        self.interfaceController = interfaceController
        self.carWindow = window

        let video = CarVideoViewController()
        window.rootViewController = video
        carVideo = video
        playback.carScreenActive = true

        let map = CPMapTemplate()
        // Top bar: always up when nothing is playing or it's paused; hides itself while playing
        // and comes back when the screen is tapped (CarPlay handles that).
        map.automaticallyHidesNavigationBar = false
        let browse = CPBarButton(title: "Browse") { [weak self] _ in
            // Leaving the video to browse pauses it (like the down arrow on the phone).
            if let pb = self?.playback, pb.isActive, pb.isPlaying { pb.togglePlayPause() }
            self?.showBrowse()
        }
        let back10 = CPBarButton(image: Self.symbol("gobackward.10")) { [weak self] _ in
            self?.playback.skip(-10); self?.carVideo?.flashStrip()
        }
        let playPauseBar = CPBarButton(image: Self.symbol("play.fill")) { [weak self] _ in
            self?.playback.togglePlayPause(); self?.carVideo?.flashStrip()
        }
        let fwd10 = CPBarButton(image: Self.symbol("goforward.10")) { [weak self] _ in
            self?.playback.skip(10); self?.carVideo?.flashStrip()
        }
        idleBar = ([browse], [])
        playingBar = ([browse, back10], [playPauseBar, fwd10])
        playPauseBarButton = playPauseBar
        map.leadingNavigationBarButtons = [browse]
        map.trailingNavigationBarButtons = []

        let back = CPMapButton { [weak self] _ in self?.playback.skip(-10) }
        back.image = Self.symbol("gobackward.10")
        let playPause = CPMapButton { [weak self] _ in self?.playback.togglePlayPause() }
        playPause.image = Self.symbol("playpause.fill")
        let forward = CPMapButton { [weak self] _ in self?.playback.skip(10) }
        forward.image = Self.symbol("goforward.10")
        let next = CPMapButton { [weak self] _ in self?.playback.playNext() }
        next.image = Self.symbol("forward.end.fill")
        map.mapButtons = [back, playPause, forward, next]
        // Keep the playback buttons on screen (the car screen doesn't pass touches to the video itself).
        map.hidesButtonsWithNavigationBar = false
        playPauseButton = playPause

        map.mapDelegate = self
        mapTemplate = map
        interfaceController.setRootTemplate(map, animated: false, completion: nil)

        playback.$isPlaying
            .receive(on: RunLoop.main)
            .sink { [weak self] playing in
                let img = Self.symbol(playing ? "pause.fill" : "play.fill")
                self?.playPauseButton?.image = img
                self?.playPauseBarButton?.image = img
                // Get the bar out of the way while watching; tap the screen to bring it back.
                self?.mapTemplate?.automaticallyHidesNavigationBar = playing
            }
            .store(in: &cancellables)

        playback.$isActive
            .receive(on: RunLoop.main)
            .sink { [weak self] active in
                guard let self, let map = self.mapTemplate else { return }
                let bar = active ? self.playingBar : self.idleBar
                map.leadingNavigationBarButtons = bar.0
                map.trailingNavigationBarButtons = bar.1
                if active {
                    // Something started (here or on the phone): show the video.
                    self.goToVideo()
                    self.carVideo?.flashStrip()
                } else {
                    map.automaticallyHidesNavigationBar = false
                    // Nothing playing: go straight to Browse.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        guard let self, !self.playback.isActive else { return }
                        self.showBrowse(automatic: true)
                    }
                }
            }
            .store(in: &cancellables)
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didDisconnect interfaceController: CPInterfaceController,
                                  from window: CPWindow) {
        cancellables.removeAll()
        playback.carScreenActive = false
        // Leave it playing on the phone? Safer to pause when the car disconnects.
        if playback.isPlaying { playback.togglePlayPause() }
        self.interfaceController = nil
        self.carWindow = nil
        self.mapTemplate = nil
    }

    // MARK: - Browsing

    /// Opens Browse right away with what's already loaded, then refreshes it in place from Plex.
    private func showBrowse(automatic: Bool = false) {
        // Opened automatically: skip if something else is already on screen or playback has started.
        if automatic && ((interfaceController?.templates.count ?? 0) > 1 || playback.isActive) { return }
        let haveData = !app.sections.isEmpty
        let list = CPListTemplate(title: "Ice", sections: haveData ? browseSections() : [
            CPListSection(items: [CPListItem(text: "Loading…", detailText: nil)]),
        ])
        push(list, animated: !automatic)
        Task {
            if haveData { await app.refreshContinueWatching() } else { await app.refreshHome() }
            list.updateSections(browseSections())
        }
    }

    private func browseSections() -> [CPListSection] {
            var sections: [CPListSection] = []

            if playback.isActive, playback.isLive, let ch = playback.liveChannel {
                var rows: [CPListItem] = []
                for (text, symbol, step) in [("Next channel", "chevron.down.circle", 1), ("Previous channel", "chevron.up.circle", -1)] {
                    let r = CPListItem(text: text, detailText: nil, image: Self.symbol(symbol))
                    r.handler = { [weak self] _, done in
                        self?.playback.channelStep(step)
                        self?.goToVideo()
                        done()
                    }
                    rows.append(r)
                }
                let stop = CPListItem(text: "Stop", detailText: ch.name, image: Self.symbol("stop.fill"))
                stop.handler = { [weak self] _, done in
                    Task { await self?.playback.stop() }
                    self?.goToVideo()
                    done()
                }
                rows.append(stop)
                sections.append(CPListSection(items: rows, header: "Now Playing · \(ch.name)", sectionIndexTitle: nil))
            } else if playback.isActive, let cur = playback.current {
                var rows: [CPListItem] = []
                if let next = playback.nextItem {
                    let r = CPListItem(text: "Play next episode", detailText: Self.subtitle(for: next),
                                       image: Self.symbol("forward.end.fill"))
                    r.handler = { [weak self] _, done in
                        self?.playback.playNext()
                        self?.goToVideo()
                        done()
                    }
                    rows.append(r)
                }
                let stop = CPListItem(text: "Stop", detailText: "Saves your spot in \(Self.title(for: cur))",
                                      image: Self.symbol("stop.fill"))
                stop.handler = { [weak self] _, done in
                    Task { await self?.playback.stop() }
                    self?.goToVideo()
                    done()
                }
                rows.append(stop)
                sections.append(CPListSection(items: rows, header: "Now Playing", sectionIndexTitle: nil))
            }

            let cwItems = Array(app.continueWatching.prefix(12))
            if !cwItems.isEmpty {
                let posters = makePosterRow(cwItems)
                let cw = cwItems.map { makeItemRow($0) }
                sections.append(CPListSection(items: [posters] + cw, header: "Continue Watching", sectionIndexTitle: nil))
            }

            if LiveTV.shared.configured {
                let lt = CPListItem(text: "Live TV", detailText: LiveTV.shared.active?.name,
                                    image: Self.symbol("antenna.radiowaves.left.and.right"))
                lt.accessoryType = .disclosureIndicator
                lt.handler = { [weak self] _, done in
                    self?.showLiveTV()
                    done()
                }
                sections.append(CPListSection(items: [lt], header: nil, sectionIndexTitle: nil))
            }

            let libs: [CPListItem] = app.visibleSections.map { section in
                let row = CPListItem(text: section.title, detailText: nil,
                                     image: UIImage(systemName: section.type == "show" ? "tv" : "film"))
                row.accessoryType = .disclosureIndicator
                row.handler = { [weak self] _, done in
                    self?.showLibrary(section)
                    done()
                }
                return row
            }
            if !libs.isEmpty {
                sections.append(CPListSection(items: libs, header: "Libraries", sectionIndexTitle: nil))
            }
            if sections.isEmpty {
                let empty = CPListItem(text: app.server == nil ? "Sign in on your phone first" : "Nothing here yet",
                                       detailText: nil)
                sections.append(CPListSection(items: [empty]))
            }

        return sections
    }

    // MARK: - Live TV

    /// Favorites and Recently watched first (one tap to watch), then the channel groups.
    private func showLiveTV() {
        let live = LiveTV.shared
        live.refresh()
        var sections: [CPListSection] = []
        let maxRows = max(CPListTemplate.maximumItemCount - 10, 20)
        for (gid, title) in [(LiveTV.favoritesID, "Favorites"), (LiveTV.recentID, "Recently watched")] {
            let chans = Array(live.channelList(in: gid, sort: "number", search: "").prefix(12))
            if !chans.isEmpty {
                sections.append(CPListSection(items: chans.map { liveRow($0, list: chans) }, header: title, sectionIndexTitle: nil))
            }
        }
        let groups = live.orderedGroups.filter { $0 != LiveTV.favoritesID && $0 != LiveTV.recentID && live.count($0) > 0 }
        let rows: [CPListItem] = groups.prefix(maxRows).map { gid in
            let r = CPListItem(text: live.groupName(gid), detailText: "\(live.count(gid)) channels")
            r.accessoryType = .disclosureIndicator
            r.handler = { [weak self] _, done in
                self?.showLiveGroup(gid)
                done()
            }
            return r
        }
        if !rows.isEmpty { sections.append(CPListSection(items: rows, header: "Channel groups", sectionIndexTitle: nil)) }
        if sections.isEmpty {
            sections = [CPListSection(items: [CPListItem(text: live.loading ? "Loading channels…" : "No channels yet", detailText: nil)])]
        }
        push(CPListTemplate(title: "Live TV", sections: sections), animated: true)
    }

    private func showLiveGroup(_ gid: String) {
        let live = LiveTV.shared
        let all = live.channelList(in: gid, sort: "number", search: "")
        let chans = Array(all.prefix(max(CPListTemplate.maximumItemCount - 5, 20)))
        live.wantGuide(chans.prefix(25).map(\.id))
        let list = CPListTemplate(title: live.groupName(gid),
                                  sections: [CPListSection(items: chans.map { liveRow($0, list: all) })])
        push(list, animated: true)
        // what's on now, once the guide arrives
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self else { return }
            list.updateSections([CPListSection(items: chans.map { self.liveRow($0, list: all) })])
        }
    }

    private func liveRow(_ ch: LiveChannel, list: [LiveChannel]) -> CPListItem {
        let now = LiveTV.shared.nowNext(ch.id).0
        let detail = [ch.num > 0 ? "\(ch.num)" : nil, now.map { "\($0.title) · \(LiveFormat.timeLeft($0.left())) left" }]
            .compactMap { $0 }.joined(separator: " · ")
        let row = CPListItem(text: ch.name, detailText: detail.isEmpty ? nil : detail)
        if let p = now?.progress() { row.playbackProgress = CGFloat(p) }
        row.isPlaying = playback.liveChannel?.id == ch.id
        row.handler = { [weak self] _, done in
            self?.goToVideo()
            Task { await self?.playback.playLive(ch, list: list) }
            done()
        }
        if let url = ch.logoURL {
            Task {
                if let result = try? await URLSession.shared.dataCompat(from: url), let img = UIImage(data: result.0) {
                    row.setImage(self.fitImage(img, size: CPListItem.maximumImageSize))
                }
            }
        }
        return row
    }

    /// Channel logos are shown whole (not cropped like posters).
    private func fitImage(_ img: UIImage, size: CGSize) -> UIImage {
        let scale = max(interfaceController?.carTraitCollection.displayScale ?? 0, 2)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let s = min(size.width / max(img.size.width, 1), size.height / max(img.size.height, 1))
            let w = img.size.width * s, h = img.size.height * s
            img.draw(in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))
        }
    }

    private func showLibrary(_ section: PlexSection) {
        let client = app.client
        Task {
            async let recentTask = client.recentlyAdded(section: section.key, count: 25)
            async let allTask = client.items(section: section.key, sort: "titleSort",
                                                 unwatchedOnly: false, start: 0,
                                                 size: max(CPListTemplate.maximumItemCount - 25, 25))
            let recent = (try? await recentTask) ?? []
            let all = (try? await allTask)?.items ?? []

            var sections: [CPListSection] = []
            if !recent.isEmpty {
                sections.append(CPListSection(items: recent.map { makeItemRow($0) },
                                              header: "Recently Added", sectionIndexTitle: nil))
            }
            if !all.isEmpty {
                sections.append(CPListSection(items: all.map { makeItemRow($0) },
                                              header: "A–Z", sectionIndexTitle: nil))
            }
            let list = CPListTemplate(title: section.title, sections: sections)
            push(list, animated: true)
        }
    }

    private func showChildren(of item: PlexItem) {
        Task {
            let kids = (try? await app.client.children(of: item.ratingKey.value)) ?? []
            var rows: [CPListItem] = []
            if item.type == "show" {
                let next = CPListItem(text: "Play next episode", detailText: nil,
                                      image: UIImage(systemName: "play.fill"))
                next.handler = { [weak self] _, done in
                    self?.startPlayback(item)
                    done()
                }
                rows.append(next)
            }
            rows.append(contentsOf: kids.map { makeItemRow($0) })
            let list = CPListTemplate(title: item.title ?? "", sections: [CPListSection(items: rows)])
            push(list, animated: true)
        }
    }

    /// Show name for episodes, title for everything else.
    static func title(for item: PlexItem) -> String {
        item.type == "episode" ? (item.grandparentTitle ?? item.displayTitle) : item.displayTitle
    }

    /// "S5 · E10 · Weight" for episodes, the year (or other subtitle) for everything else.
    static func subtitle(for item: PlexItem) -> String? {
        if item.type == "episode" {
            var bits: [String] = []
            if let s = item.parentIndex { bits.append("S\(s)") }
            if let e = item.index { bits.append("E\(e)") }
            if let t = item.title, !t.isEmpty { bits.append(t) }
            return bits.isEmpty ? item.displaySubtitle : bits.joined(separator: " · ")
        }
        return item.displaySubtitle
    }

    /// Continue Watching as one row of posters; tap a poster to resume it.
    private func makePosterRow(_ items: [PlexItem]) -> CPListImageRowItem {
        let shown = Array(items.prefix(CPMaximumNumberOfGridImages))
        let size = CPListImageRowItem.maximumImageSize
        let blank = carImage(UIImage.from(color: UIColor(white: 0.2, alpha: 1), size: size), size: size)
        let row = CPListImageRowItem(text: "Continue Watching", images: shown.map { _ in blank })
        row.listImageRowHandler = { [weak self] _, index, done in
            if index < shown.count { self?.startPlayback(shown[index]) }
            done()
        }
        row.handler = { _, done in done() }
        Task {
            var images = shown.map { _ in blank }
            for (i, item) in shown.enumerated() {
                guard let url = app.client.imageURL(item.posterPath, width: 600, height: 900),
                      let result = try? await URLSession.shared.dataCompat(from: url),
                      let img = UIImage(data: result.0) else { continue }
                images[i] = carImage(img, size: size)
                row.update(images)
            }
        }
        return row
    }

    /// Redraws a picture at exactly the size CarPlay shows it, at the car screen's pixel density,
    /// so CarPlay doesn't scale a small phone image up (which is what made the posters blurry).
    private func carImage(_ img: UIImage, size: CGSize) -> UIImage {
        let traits = interfaceController?.carTraitCollection
        let scale = max(traits?.displayScale ?? 0, 2)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        let out = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor(white: 0.12, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            // fill the space, cropping the edges evenly
            let s = max(size.width / max(img.size.width, 1), size.height / max(img.size.height, 1))
            let w = img.size.width * s, h = img.size.height * s
            img.draw(in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))
        }
        guard let traits else { return out }
        let asset = UIImageAsset()
        asset.register(out, with: traits)
        return asset.image(with: traits)
    }

    /// One row in a CarPlay list. Playable items start playing; shows/seasons drill down.
    private func makeItemRow(_ item: PlexItem) -> CPListItem {
        let row = CPListItem(text: Self.title(for: item), detailText: Self.subtitle(for: item))
        if let p = item.progress {
            row.playbackProgress = CGFloat(p)
        }
        if item.isWatched { row.accessoryType = .none }
        if !item.isPlayable { row.accessoryType = .disclosureIndicator }

        row.handler = { [weak self] _, done in
            if item.isPlayable { self?.startPlayback(item) }
            else { self?.showChildren(of: item) }
            done()
        }

        // Load the poster in the background.
        if let url = app.client.imageURL(item.posterPath, width: 240, height: 360) {
            Task {
                if let result = try? await URLSession.shared.dataCompat(from: url),
                   let img = UIImage(data: result.0) {
                    row.setImage(self.carImage(img, size: CPListItem.maximumImageSize))
                }
            }
        }
        return row
    }

    // MARK: - Screen changes (one at a time: CarPlay crashes the app if two overlap)

    private var navigating = false

    /// Back to the video screen (the root), unless we're already there or a change is under way.
    private func goToVideo() {
        guard let ic = interfaceController, ic.templates.count > 1 else { return }
        if navigating {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.goToVideo() }
            return
        }
        navigating = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.navigating = false }
        ic.popToRootTemplate(animated: true) { [weak self] _, _ in self?.navigating = false }
    }

    private func push(_ template: CPTemplate, animated: Bool) {
        guard let ic = interfaceController else { return }
        if navigating {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.push(template, animated: animated) }
            return
        }
        navigating = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.navigating = false }
        ic.pushTemplate(template, animated: animated) { [weak self] _, _ in self?.navigating = false }
    }

    private func startPlayback(_ item: PlexItem) {
        Task {
            goToVideo()
            await playback.play(item)
        }
    }
}

extension UIImage {
    static func from(color: UIColor, size: CGSize) -> UIImage {
        UIGraphicsImageRenderer(size: size).image { ctx in
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }
}

// The bottom info strip follows the top bar: shown together, hidden together.
extension CarPlaySceneDelegate: CPMapTemplateDelegate {
    func mapTemplateDidShowNavigationBar(_ mapTemplate: CPMapTemplate) {
        carVideo?.setBarShown(true)
    }

    func mapTemplateDidDismissNavigationBar(_ mapTemplate: CPMapTemplate) {
        carVideo?.setBarShown(false)
    }
}

// MARK: - The video on the car screen

final class CarVideoViewController: UIViewController {
    private let idleLabel = UILabel()

    // Steering wheel test: knob / touchpad / arrow presses the car sends to the CarPlay screen.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if PlaybackManager.wheelTest {
            for p in presses { IceLog.info("WHEEL: car screen press \(Self.pressName(p)) starts") }
        }
        super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if PlaybackManager.wheelTest {
            for p in presses { IceLog.info("WHEEL: car screen press \(Self.pressName(p)) ends") }
        }
        super.pressesEnded(presses, with: event)
    }

    private static func pressName(_ p: UIPress) -> String {
        switch p.type {
        case .upArrow: return "up"
        case .downArrow: return "down"
        case .leftArrow: return "left"
        case .rightArrow: return "right"
        case .select: return "select"
        case .menu: return "menu/back"
        case .playPause: return "play/pause"
        default: return "type \(p.type.rawValue)\(p.key.map { " key " + $0.charactersIgnoringModifiers } ?? "")"
        }
    }
    // Bottom strip: title, time and progress (can't be tapped; the buttons live in the top bar).
    private let strip = UIView()
    private let stripTitle = UILabel()
    private let stripTime = UILabel()
    private let stripProgress = UIProgressView(progressViewStyle: .default)
    private var barShown = false
    private var hideStrip: DispatchWorkItem?

    func setBarShown(_ shown: Bool) {
        if shown { flashStrip() } else { barShown = false; updateStrip(animated: true) }
    }

    /// Show the title/time strip for a few seconds (CarPlay doesn't reliably say when its top bar hides).
    func flashStrip() {
        barShown = true
        updateStrip(animated: true)
        hideStrip?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.barShown = false
            self?.updateStrip(animated: true)
        }
        hideStrip = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    private func updateStrip(animated: Bool) {
        let pb = PlaybackManager.shared
        let show = pb.isActive && (barShown || !pb.isPlaying)
        let change = { self.strip.alpha = show ? 1 : 0 }
        if animated { UIView.animate(withDuration: 0.25, animations: change) } else { change() }
        if let item = pb.current {
            let sub = CarPlaySceneDelegate.subtitle(for: item)
            stripTitle.text = CarPlaySceneDelegate.title(for: item) + (sub.map { "  ·  " + $0 } ?? "")
        }
        stripTime.text = "\(timeString(pb.currentTime)) / \(timeString(pb.duration))"
        stripProgress.progress = pb.duration > 0 ? Float(pb.currentTime / pb.duration) : 0
    }

    private func buildStrip() {
        strip.backgroundColor = UIColor.black.withAlphaComponent(0.72)
        strip.isUserInteractionEnabled = false
        strip.alpha = 0
        stripTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        stripTitle.textColor = .white
        stripTime.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        stripTime.textColor = UIColor.white.withAlphaComponent(0.75)
        stripTime.setContentCompressionResistancePriority(.required, for: .horizontal)
        stripProgress.progressTintColor = UIColor(Color.ice)
        stripProgress.trackTintColor = UIColor.white.withAlphaComponent(0.25)
        for v in [strip, stripTitle, stripTime, stripProgress] { v.translatesAutoresizingMaskIntoConstraints = false }
        view.addSubview(strip)
        strip.addSubview(stripTitle)
        strip.addSubview(stripTime)
        strip.addSubview(stripProgress)
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            strip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            strip.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stripProgress.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 16),
            stripProgress.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -16),
            stripProgress.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -10),
            stripTitle.leadingAnchor.constraint(equalTo: stripProgress.leadingAnchor),
            stripTitle.bottomAnchor.constraint(equalTo: stripProgress.topAnchor, constant: -8),
            stripTitle.trailingAnchor.constraint(lessThanOrEqualTo: stripTime.leadingAnchor, constant: -12),
            stripTime.trailingAnchor.constraint(equalTo: stripProgress.trailingAnchor),
            stripTime.centerYAnchor.constraint(equalTo: stripTitle.centerYAnchor),
            strip.topAnchor.constraint(equalTo: stripTitle.topAnchor, constant: -10),
        ])
    }
    private let statusLabel = UILabel()
    private var cancellables = Set<AnyCancellable>()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        // Take over the shared video view from the phone.
        let video = PlaybackManager.shared.videoView
        video.removeFromSuperview()
        video.frame = view.bounds
        video.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(video)

        idleLabel.text = "Ice\nTap Browse to pick something"
        idleLabel.numberOfLines = 0
        idleLabel.textAlignment = .center
        idleLabel.textColor = .lightGray
        idleLabel.font = .systemFont(ofSize: 22, weight: .semibold)

        statusLabel.textAlignment = .center
        statusLabel.textColor = .systemYellow
        statusLabel.font = .systemFont(ofSize: 20, weight: .bold)
        statusLabel.numberOfLines = 0

        for l in [idleLabel, statusLabel] {
            l.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(l)
            NSLayoutConstraint.activate([
                l.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                l.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 20),
            ])
        }
        idleLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor).isActive = true
        statusLabel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -78).isActive = true

        buildStrip()
        let pb = PlaybackManager.shared
        pb.$isPlaying.removeDuplicates().dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.flashStrip() }
            .store(in: &cancellables)
        pb.$currentTime.combineLatest(pb.$isPlaying, pb.$isActive)
            .throttle(for: .milliseconds(500), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in self?.updateStrip(animated: true) }
            .store(in: &cancellables)
        pb.$isActive
            .receive(on: RunLoop.main)
            .sink { [weak self] active in self?.idleLabel.isHidden = active }
            .store(in: &cancellables)

        pb.$heldForMotion.combineLatest(pb.$waitingForSignal, pb.$errorMessage)
            .receive(on: RunLoop.main)
            .sink { [weak self] held, waiting, error in
                if held { self?.statusLabel.text = "Paused while moving" }
                else if waiting { self?.statusLabel.text = "No signal — will continue when it's back" }
                else { self?.statusLabel.text = error }
            }
            .store(in: &cancellables)
    }
}
