import SwiftUI
import UIKit
import AVKit

/// Apple's AirPlay button: lists Apple TVs, AirPlay TVs and speakers. Picking one moves the video there.
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.prioritizesVideoDevices = true
        v.tintColor = .white
        v.activeTintColor = UIColor(Color.ice)
        v.backgroundColor = .clear
        return v
    }

    func updateUIView(_ v: AVRoutePickerView, context: Context) {}
}

/// Full-screen player on the phone. When video is on the car screen, shows remote controls instead.
struct PlayerScreen: View {
    @EnvironmentObject var playback: PlaybackManager

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if playback.carScreenActive {
                CarRemoteView()
                    .overlayCompat(alignment: .topLeading) { CloseButton(minimizes: false).padding() }
            } else if playback.isActive {
                PlayerView()
            } else if let err = playback.errorMessage {
                ErrorPanel(message: err)
            } else {
                OrangeSpinner(size: 56)
                CloseButton(minimizes: false)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding()
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(playback.isActive && !playback.carScreenActive)
    }
}

// MARK: - Video + controls

private struct PlayerView: View {
    @EnvironmentObject var playback: PlaybackManager
    @EnvironmentObject var app: AppState

    @State private var controlsVisible = true
    @State private var hideTask: Task<Void, Never>?
    @State private var scrubbing = false
    @State private var scrubValue: Double = 0
    @State private var showAudioDelay = false
    @State private var showSubtitleTiming = false
    @State private var showSubtitleSearch = false

    private let barHeight: CGFloat = 96

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.width < 640
            ZStack(alignment: .bottom) {
                VideoHost()
                    .ignoresSafeArea()

                // Tap the picture: pause/play if that's turned on in Settings, otherwise show/hide the bar.
                // Double tap: zoom in 3 steps, 4th back to normal. Pinch: zoom to any size, drag to move.
                // iOS's own touch handling (SwiftUI's taps + pinch fight each other on iOS 14).
                TouchLayer(
                    onTap: { tapped() },
                    onDoubleTap: { playback.zoomStepTap(in: geo.size) },
                    onPinch: { factor, dx, dy in playback.pinch(factor: factor, dx: dx, dy: dy, in: geo.size) },
                    canPan: { playback.zoomScale > 1 }
                )
                .ignoresSafeArea()

                if let tv = playback.castingTo {
                    let dlna = playback.castDevice != nil
                    VStack(spacing: 14) {
                        Image(systemName: dlna ? "tv" : "airplayvideo").font(.system(size: 60, weight: .light)).foregroundColor(Color.ice)
                        Text("Playing on \(tv)").font(.title3.bold())
                        Text(dlna
                             ? "Use these controls — you can leave Ice and it keeps playing. Tap the Cast button to bring it back to the phone."
                             : "Use these controls or the TV remote. Tap the AirPlay button to bring it back to the phone.")
                            .font(.footnote).foregroundColor(.white.opacity(0.7)).multilineTextAlignment(.center)
                            .padding(.horizontal, 40)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                }

                Group {
                    if playback.isBuffering && playback.serverRefusal != 0 && !playback.offline {
                        VStack(spacing: 14) {
                            OrangeSpinner(size: 56)
                            Text(playback.serverRefusal == 503 ? "Plex is refusing this file (503) — trying again"
                                 : playback.serverRefusal == 404 ? "The file is missing on the server (404) — trying again"
                                 : "The server answered \(playback.serverRefusal) — trying again")
                                .font(.callout.weight(.semibold))
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .bg(.black.opacity(0.6), Capsule())
                        }
                    } else if playback.waitingForSignal {
                        VStack(spacing: 14) {
                            OrangeSpinner(size: 56)
                            Text("No signal — will pick up where it left off")
                                .font(.callout.weight(.semibold))
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .bg(.black.opacity(0.6), Capsule())
                        }
                    } else if (playback.isBuffering || playback.switching) && !scrubbing {
                        OrangeSpinner(size: 56)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)

                VStack(spacing: 8) {
                    if playback.offline && !playback.waitingForSignal {
                        Label("No signal · playing from \(timeString(playback.bufferedAhead)) saved",
                              systemImage: "wifi.slash")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .bg(.black.opacity(0.65), Capsule())
                    }
                    if let toast = playback.toast {
                        Text(toast)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .bg(.black.opacity(0.75), Capsule())
                    }
                }
                .padding(.top, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(false)

                // Skip Intro / Up Next float above the bar and stay up even when the bar hides.
                VStack(alignment: .trailing) {
                    if let secs = playback.upNextSeconds, let next = playback.nextItem {
                        UpNextCard(next: next, seconds: secs)
                    } else if let m = playback.skipMarker {
                        Button {
                            playback.skipCurrentMarker()
                        } label: {
                            Text(m.isIntro ? "Skip Intro" : "Skip Credits")
                                .font(.subheadline.weight(.bold))
                                .padding(.horizontal, 20).padding(.vertical, 11)
                                .bg(.black.opacity(0.75), RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.85), lineWidth: 1.5))
                        }
                    }
                }
                .padding(.trailing, 20)
                .padding(.bottom, controlsVisible ? (compact ? 150 : barHeight) + 16 : 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)

                if controlsVisible {
                    CloseButton()
                        .padding(.leading, 16)
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .transition(.opacity)
                    HStack(spacing: 12) {
                        if playback.pipReady && playback.castDevice == nil {
                            Button { playback.startPiP() } label: {
                                Image(systemName: "pip.enter")
                                    .font(.system(size: 19, weight: .semibold))
                                    .frame(width: 44, height: 44)
                                    .bg(.black.opacity(0.45), Circle())
                            }
                            .foregroundColor(.white)
                        }
                        CastButton(onClose: scheduleHide, onOpen: { hideTask?.cancel() })
                        AirPlayButton()
                            .frame(width: 44, height: 44)
                            .bg(.black.opacity(0.45), Circle())
                    }
                    .padding(.trailing, 16)
                    .padding(.top, 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .transition(.opacity)
                    bar(compact: compact)
                        .transition(.opacity)
                }

                if let err = playback.errorMessage {
                    ErrorPanel(message: err)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .foregroundColor(.white)
        .onAppear { scheduleHide() }
        .onChange(of: playback.isPlaying) { _ in scheduleHide() }
        .onChange(of: playback.castingTo) { tv in
            if tv != nil { hideTask?.cancel(); withAnimation { controlsVisible = true } } else { scheduleHide() }
        }
        .sheet(isPresented: $showAudioDelay, onDismiss: scheduleHide) {
            AdjustSheet(title: "Audio delay",
                        note: "For \(playback.audioOutputName). Saved for this device and used automatically whenever it's connected.",
                        value: playback.audioDelayMs, step: 50,
                        minusLabel: "Sound earlier", plusLabel: "Sound later",
                        describe: { $0 < 0 ? "Sound plays earlier" : ($0 > 0 ? "Sound plays later" : "No adjustment") },
                        onChange: { playback.setAudioDelay($0) })
                .sheetHeight(330)
        }
        .sheet(isPresented: $showSubtitleTiming, onDismiss: scheduleHide) {
            AdjustSheet(title: "Subtitle timing", note: "For this video.",
                        value: playback.subtitleDelayMs, step: 100,
                        minusLabel: "Earlier", plusLabel: "Later",
                        describe: { $0 < 0 ? "Subtitles show earlier" : ($0 > 0 ? "Subtitles show later" : "No adjustment") },
                        onChange: { playback.setSubtitleDelay($0) })
                .sheetHeight(300)
        }
        .sheet(isPresented: $showSubtitleSearch, onDismiss: scheduleHide) {
            if let item = playback.current, !item.isLive {
                SubtitleSearchSheet(ratingKey: item.ratingKey.value) { playback.downloadSubtitle($0) }
            }
        }
    }

    // MARK: Bottom bar (layout A1)

    @ViewBuilder
    private func bar(compact: Bool) -> some View {
        VStack(spacing: 0) {
            if playback.isLive {
                Color.clear.frame(height: 22)
            } else {
                ScrubBar(current: playback.currentTime,
                         buffered: playback.bufferedAhead,
                         duration: playback.duration) { time, dragging in
                    scrubValue = time
                    if dragging {
                        if !scrubbing { scrubbing = true; hideTask?.cancel() }
                    } else {
                        playback.seek(to: time)
                        scrubbing = false
                        scheduleHide()
                    }
                }
                .frame(height: 22)
                .padding(.horizontal, 12)
            }

            if compact {
                VStack(spacing: 6) {
                    HStack(alignment: .center) {
                        info
                        Spacer(minLength: 8)
                        rightButtons
                    }
                    // X sits halfway between Next and the edge so it isn't hit by accident.
                    HStack(spacing: 0) {
                        Spacer(minLength: 0).frame(maxWidth: .infinity)
                        transport
                        HStack(spacing: 0) { Spacer(minLength: 0); closeButton; Spacer(minLength: 0) }
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            } else {
                // Equal-width halves keep play centered; the X sits halfway between Next and the right buttons.
                HStack(spacing: 0) {
                    HStack(spacing: 0) { info; Spacer(minLength: 12) }
                        .frame(maxWidth: .infinity)
                    transport
                    HStack(spacing: 0) {
                        Spacer(minLength: 8)
                        closeButton
                        Spacer(minLength: 8)
                        rightButtons
                    }
                    .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 8)
                .frame(height: barHeight - 22)
            }
        }
        .background(Color(red: 0.06, green: 0.06, blue: 0.08).opacity(0.92).ignoresSafeArea(edges: .bottom))
    }

    private var info: some View {
        VStack(alignment: .leading, spacing: 2) {
            if playback.isLive, let item = playback.current {
                Text(item.title ?? "Live TV").font(.headline).lineLimit(1)
                Text(playback.liveLine).font(.caption).foregroundColor(.white.opacity(0.65)).lineLimit(2)
                HStack(spacing: 5) {
                    Circle().fill(Color.red).frame(width: 7, height: 7)
                    Text("LIVE").font(.caption.weight(.bold))
                }
                .foregroundColor(.white.opacity(0.85))
            } else if let item = playback.current {
                Text(item.displayTitle).font(.headline).lineLimit(1)
                Text(item.type == "episode" ? (item.displaySubtitle ?? "") : (item.year.map(String.init) ?? ""))
                    .font(.caption).foregroundColor(.white.opacity(0.65)).lineLimit(1)
            }
            if !playback.isLive {
                let shown = scrubbing ? scrubValue : playback.currentTime
                Text("\(timeString(shown)) / \(timeString(playback.duration))"
                     + (playback.bufferedAhead > 1 ? "  ·  \(timeString(playback.bufferedAhead)) loaded" : ""))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundColor(.white.opacity(0.65))
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: 260, alignment: .leading)
    }

    /// Previous | ⟲10  ▶  10⟳ | Next — previous/next sit apart behind dividers so they're hard to hit by accident.
    private var transport: some View {
        let isEpisode = playback.current?.type == "episode"
        if playback.isLive {
            // Live TV: previous channel | play/pause | next channel
            return AnyView(HStack(spacing: 0) {
                barButton("chevron.up.circle", size: 26) { playback.channelStep(-1) }
                Spacer().frame(width: 22)
                Button {
                    playback.togglePlayPause()
                    scheduleHide()
                } label: {
                    Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 24, weight: .bold))
                        .frame(width: 54, height: 54)
                        .bg(.white.opacity(0.15), Circle())
                }
                Spacer().frame(width: 22)
                barButton("chevron.down.circle", size: 26) { playback.channelStep(1) }
            })
        }
        return AnyView(HStack(spacing: 0) {
            barButton("backward.end.fill", size: 20) { playback.previous() }
            Spacer().frame(width: 20)
            Rectangle().fill(Color.white.opacity(0.25)).frame(width: 1.5, height: 30)
            Spacer().frame(width: 24)
            barButton("gobackward.10", size: 26) { playback.skip(-10) }
            Spacer().frame(width: 16)
            Button {
                playback.togglePlayPause()
                scheduleHide()
            } label: {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 24, weight: .bold))
                    .frame(width: 54, height: 54)
                    .bg(.white.opacity(0.15), Circle())
            }
            Spacer().frame(width: 16)
            barButton("goforward.10", size: 26) { playback.skip(10) }
            Spacer().frame(width: 24)
            Rectangle().fill(Color.white.opacity(0.25)).frame(width: 1.5, height: 30)
                .opacity(isEpisode ? 1 : 0)
            Spacer().frame(width: 20)
            barButton("forward.end.fill", size: 20) { playback.playNext() }
                .opacity(isEpisode ? (playback.nextItem == nil ? 0.35 : 1) : 0)
                .disabled(!isEpisode || playback.nextItem == nil)
        })
    }

    /// Stop the video (saves the spot) and close the player.
    private var closeButton: some View {
        Button {
            Task { await playback.stop() }
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 19, weight: .bold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
    }

    private var rightButtons: some View {
        HStack(spacing: 4) {
            TracksMenu(onOpen: { hideTask?.cancel() },
                       onSubtitleTiming: { hideTask?.cancel(); showSubtitleTiming = true },
                       onSubtitleSearch: { hideTask?.cancel(); showSubtitleSearch = true })
            Button {
                hideTask?.cancel()
                showAudioDelay = true
            } label: {
                Image(systemName: "waveform")
                    .font(.system(size: 19, weight: .semibold))
                    .overlayCompat(alignment: .bottomTrailing) {
                        Image(systemName: "clock.fill")
                            .font(.system(size: 9, weight: .bold))
                            .offset(x: 5, y: 4)
                    }
                    .frame(width: 44, height: 44)
            }
        }
    }

    private func barButton(_ symbol: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button {
            action()
            scheduleHide()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .frame(width: 46, height: 46)
                .contentShape(Rectangle())
        }
    }

    @State private var lastMagnification: CGFloat = 1
    @State private var lastDrag: CGSize = .zero

    private func pinchGesture(_ size: CGSize) -> some Gesture {
        MagnificationGesture()
            .simultaneously(with: DragGesture(minimumDistance: 8))
            .onChanged { v in
                var factor: CGFloat = 1
                if let m = v.first {
                    factor = m / lastMagnification
                    lastMagnification = m
                }
                var dx: CGFloat = 0, dy: CGFloat = 0
                if let d = v.second {
                    dx = d.translation.width - lastDrag.width
                    dy = d.translation.height - lastDrag.height
                    lastDrag = d.translation
                }
                playback.pinch(factor: factor, dx: dx, dy: dy, in: size)
            }
            .onEnded { _ in
                lastMagnification = 1
                lastDrag = .zero
            }
    }

    private func tapped() {
        if app.tapToPause {
            playback.togglePlayPause()
            withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = true }
        } else {
            withAnimation(.easeInOut(duration: 0.2)) { controlsVisible.toggle() }
        }
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard playback.isPlaying, playback.castingTo == nil else { return }   // casting: keep the remote up
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled && !scrubbing && !showAudioDelay && !showSubtitleTiming {
                withAnimation(.easeInOut(duration: 0.3)) { controlsVisible = false }
            }
        }
    }
}

/// "Up next" countdown card with Play now / Cancel.
private struct UpNextCard: View {
    @EnvironmentObject var playback: PlaybackManager
    let next: PlexItem
    let seconds: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("UP NEXT · PLAYING IN \(seconds)")
                .font(.caption.weight(.bold))
                .foregroundColor(Color.ice)
            Text(next.title ?? "Next episode").font(.headline).lineLimit(1)
            Text(episodeCode(next)).font(.caption).foregroundColor(.white.opacity(0.65))
            HStack(spacing: 10) {
                Button {
                    playback.playUpNextNow()
                } label: {
                    Text("Play now").font(.subheadline.weight(.bold)).frame(maxWidth: .infinity)
                }
                .prominentButton()
                .iceTint(Color.ice)
                .foregroundColor(.black)
                Button("Cancel") { playback.cancelUpNext() }
                    .borderedButton()
                    .iceTint(.white)
            }
            .padding(.top, 6)
        }
        .padding(16)
        .frame(width: 300)
        .bg(Color(red: 0.07, green: 0.07, blue: 0.09).opacity(0.95), RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.15)))
    }
}

/// Find subtitles online through the Plex server (it searches OpenSubtitles, like Plex's own apps).
private struct SubtitleSearchSheet: View {
    static let languages: [(String, String)] = [
        ("English", "en"), ("Spanish", "es"), ("French", "fr"), ("German", "de"), ("Italian", "it"),
        ("Portuguese", "pt"), ("Dutch", "nl"), ("Swedish", "sv"), ("Norwegian", "no"), ("Danish", "da"),
        ("Finnish", "fi"), ("Polish", "pl"), ("Russian", "ru"), ("Ukrainian", "uk"), ("Czech", "cs"),
        ("Hungarian", "hu"), ("Romanian", "ro"), ("Greek", "el"), ("Turkish", "tr"), ("Arabic", "ar"),
        ("Hebrew", "he"), ("Hindi", "hi"), ("Japanese", "ja"), ("Korean", "ko"), ("Chinese", "zh"),
        ("Vietnamese", "vi"), ("Thai", "th"), ("Indonesian", "id"),
    ]

    let ratingKey: String
    let onPick: (OnlineSubtitle) -> Void
    @Environment(\.presentationMode) private var presentationMode
    @State private var language = PlaybackManager.subtitleSearchLanguage
    @State private var sdh = false
    @State private var results: [OnlineSubtitle] = []
    @State private var status = "Searching…"
    @State private var searchID = 0

    var body: some View {
        NavigationView {
            List {
                Section(footer: Text("Your Plex server looks them up online (OpenSubtitles) and saves the one you pick with the video.")) {
                    Picker("Language", selection: $language) {
                        ForEach(Self.languages, id: \.1) { Text($0.0).tag($0.1) }
                    }
                    Toggle("Hearing impaired (SDH)", isOn: $sdh)
                }
                Section(header: Text(status)) {
                    ForEach(results) { r in
                        Button {
                            onPick(r)
                            presentationMode.wrappedValue.dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text((r.isPerfect ? "★ " : "") + r.name).foregroundColor(.white).lineLimit(2)
                                if !r.details.isEmpty {
                                    Text(r.details).font(.caption).foregroundColor(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .listStyle(InsetGroupedListStyle())
            .navigationBarTitle("Search for subtitles", displayMode: .inline)
            .navigationBarItems(trailing: Button("Close") { presentationMode.wrappedValue.dismiss() })
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .preferredColorScheme(.dark)
        .onAppear { search() }
        .onChange(of: language) { _ in PlaybackManager.subtitleSearchLanguage = language; search() }
        .onChange(of: sdh) { _ in search() }
    }

    private func search() {
        searchID += 1
        let id = searchID, lang = language, hi = sdh
        results = []
        status = "Searching…"
        Task { @MainActor in
            do {
                let found = try await AppState.shared.client.searchSubtitles(ratingKey, language: lang, hearingImpaired: hi)
                guard id == searchID else { return }
                results = found
                status = found.isEmpty ? "Nothing found in that language" : "\(found.count) found · tap one to use it"
            } catch {
                guard id == searchID else { return }
                status = "Couldn't search: \(error.localizedDescription)"
            }
        }
    }
}

/// − / + adjuster used for audio delay and subtitle timing.
private struct AdjustSheet: View {
    let title: String
    let note: String
    @State var value: Int
    let step: Int
    let minusLabel: String
    let plusLabel: String
    let describe: (Int) -> String
    let onChange: (Int) -> Void

    var body: some View {
        VStack(spacing: 14) {
            Text(title).font(.title3.bold())
            Text(note).font(.footnote).foregroundColor(.secondary).multilineTextAlignment(.center)
            Text(value == 0 ? "0 ms" : "\(value > 0 ? "+" : "")\(value) ms")
                .font(.system(size: 34, weight: .bold).monospacedDigit())
            Text(describe(value)).font(.subheadline).foregroundColor(.secondary)
            HStack(spacing: 12) {
                Button { set(value - step) } label: {
                    Label(minusLabel, systemImage: "chevron.left").frame(maxWidth: .infinity)
                }
                Button { set(value + step) } label: {
                    Label(plusLabel, systemImage: "chevron.right")
                        .labelStyle(TrailingIconLabelStyle())
                        .frame(maxWidth: .infinity)
                }
            }
            .borderedButton()
            .largeControl()
            Button("Reset to 0") { set(0) }
                .borderlessButton()
                .iceTint(Color.ice)
        }
        .padding(24)
        .preferredColorScheme(.dark)
    }

    private func set(_ v: Int) {
        value = max(-5000, min(5000, v))
        onChange(value)
    }
}

private struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.title
            configuration.icon
        }
    }
}

private struct CloseButton: View {
    @EnvironmentObject var playback: PlaybackManager
    /// true: pause and drop to the mini player. false: stop playback.
    var minimizes = true

    var body: some View {
        Button {
            if minimizes && playback.isActive {
                playback.minimize()
            } else {
                Task { await playback.stop() }
            }
        } label: {
            Image(systemName: minimizes && playback.isActive ? "chevron.down" : "xmark")
                .font(.system(size: 18, weight: .bold))
                .frame(width: 40, height: 40)
                .frosted(Circle())
        }
        .foregroundColor(.white)
    }
}

private struct ErrorPanel: View {
    @EnvironmentObject var playback: PlaybackManager
    @EnvironmentObject var app: AppState
    let message: String
    @State private var replacing: PlexItem?

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle").font(.largeTitle)
            Text(message).multilineTextAlignment(.center)
            if playback.castDevice != nil {
                Button("Play on this iPhone") { playback.castBackToPhone() }
                    .prominentButton().iceTint(Color.ice)
            }
            switch playback.errorFix {
            case .removeDeadCopy?:
                Button("Remove the deleted copy") { Task { await playback.removeDeadCopy() } }
                    .prominentButton().iceTint(Color.ice)
            case .replace(let item)?:
                Button("Replace this copy…") { replacing = item }
                    .prominentButton().iceTint(Color.gray)
            case nil:
                EmptyView()
            }
            Button("Close") { Task { await playback.stop() } }
                .prominentButton().iceTint(Color.ice)
        }
        .sheet(item: $replacing) { item in
            ReplaceView(item: item).environmentObject(app).environmentObject(playback)
        }
        .foregroundColor(.white)
        .padding(24)
        .bg(.black.opacity(0.7), RoundedRectangle(cornerRadius: 16))
        .padding()
    }
}

/// Hosts the shared video view that VLC draws into.
struct VideoHost: UIViewRepresentable {
    /// Changing this re-attaches the video here (used by the mini player).
    var attachKey = 0

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .black
        container.clipsToBounds = true
        attach(to: container)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        attach(to: container)
    }

    private func attach(to container: UIView) {
        let video = PlaybackManager.shared.videoView
        guard video.superview !== container else { return }
        video.removeFromSuperview()
        video.frame = container.bounds
        video.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(video)
    }
}

/// Audio language and subtitle picker (the "…" button).
private struct TracksMenu: View {
    @EnvironmentObject var playback: PlaybackManager
    let onOpen: () -> Void
    let onSubtitleTiming: () -> Void
    let onSubtitleSearch: () -> Void

    var body: some View {
        Menu {
            let audio = playback.audioTracks
            if !audio.isEmpty {
                Section(header: Text("Audio")) {
                    ForEach(audio) { t in
                        Button {
                            playback.selectAudioTrack(t.id)
                        } label: {
                            if t.id == playback.currentAudioTrack { Label(t.name, systemImage: "checkmark") }
                            else { Text(t.name) }
                        }
                    }
                }
            }
            if playback.castDevice != nil && !playback.isLive {
                Section(header: Text("Subtitles on the car screen")) {
                    Button {
                        playback.setCastSubtitles(false)
                    } label: {
                        if !playback.castSubtitlesOn { Label("Off", systemImage: "checkmark") } else { Text("Off") }
                    }
                    Button {
                        playback.setCastSubtitles(true)
                    } label: {
                        if playback.castSubtitlesOn { Label("On — pick one on the car screen", systemImage: "checkmark") }
                        else { Text("On — pick one on the car screen") }
                    }
                }
            }
            let subs = playback.subtitleTracks
            if !subs.isEmpty {
                Section(header: Text("Subtitles")) {
                    ForEach(subs) { t in
                        Button {
                            playback.selectSubtitleTrack(t.id)
                        } label: {
                            if t.id == playback.currentSubtitleTrack { Label(t.name, systemImage: "checkmark") }
                            else { Text(t.name) }
                        }
                    }
                }
            }
            if audio.isEmpty && subs.isEmpty && playback.castDevice == nil {
                Text("No other audio or subtitles")
            }
            Divider()
            Button {
                onSubtitleSearch()
            } label: {
                Label("Search for subtitles…", systemImage: "magnifyingglass")
            }
            Button {
                onSubtitleTiming()
            } label: {
                Label(playback.subtitleDelayMs == 0 ? "Subtitle timing…"
                      : "Subtitle timing… (\(playback.subtitleDelayMs > 0 ? "+" : "")\(playback.subtitleDelayMs) ms)",
                      systemImage: "clock")
            }
        } label: {
            Image(systemName: "text.bubble")
                .font(.system(size: 19, weight: .semibold))
                .frame(width: 44, height: 44)
        }
        .foregroundColor(.white)
        .simultaneousGesture(TapGesture().onEnded { onOpen() })
    }
}

// MARK: - Car screen remote

/// Phone controls while the video is on the car screen.
struct CarRemoteView: View {
    @EnvironmentObject var playback: PlaybackManager

    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "car.fill").font(.system(size: 44)).foregroundColor(Color.ice)
            Text("Playing on car screen").font(.headline)
            if let item = playback.current {
                Text(item.type == "episode" ? "\(item.displayTitle) · \(item.displaySubtitle ?? "")" : item.displayTitle)
                    .multilineTextAlignment(.center)
                    .foregroundColor(.secondary)
            }
            if playback.heldForMotion {
                Label("Paused while moving", systemImage: "hand.raised.fill")
                    .foregroundColor(.yellow)
            }

            if playback.duration > 0 {
                Slider(value: Binding(get: { playback.currentTime },
                                      set: { playback.seek(to: $0) }),
                       in: 0...playback.duration)
                    .iceTint(Color.ice)
                HStack {
                    Text(timeString(playback.currentTime))
                    Spacer()
                    Text("−" + timeString(playback.duration - playback.currentTime))
                }
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
            }

            HStack(spacing: 44) {
                Button { playback.skip(-10) } label: { Image(systemName: "gobackward.10") }
                Button { playback.togglePlayPause() } label: {
                    Image(systemName: playback.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 64))
                }
                Button { playback.skip(10) } label: { Image(systemName: "goforward.10") }
            }
            .font(.largeTitle)
            .foregroundColor(.white)
        }
        .foregroundColor(.white)
        .padding(32)
    }
}

func timeString(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "0:00" }
    let s = Int(seconds)
    let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
}


/// Taps, double taps, pinch and (when zoomed) drag on the picture, using UIKit gesture recognizers so they
/// behave the same on every iOS version: a single tap waits only for a possible second tap, pinch never
/// blocks taps, and a one-finger drag only moves the picture when it's zoomed in.
private struct TouchLayer: UIViewRepresentable {
    var onTap: () -> Void
    var onDoubleTap: () -> Void
    var onPinch: (CGFloat, CGFloat, CGFloat) -> Void
    var canPan: () -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .clear
        let c = context.coordinator
        let double = UITapGestureRecognizer(target: c, action: #selector(Coordinator.doubleTap))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: c, action: #selector(Coordinator.tap))
        single.require(toFail: double)
        let pinch = UIPinchGestureRecognizer(target: c, action: #selector(Coordinator.pinch(_:)))
        let pan = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.pan(_:)))
        pan.maximumNumberOfTouches = 2
        for g in [double, single, pinch, pan] as [UIGestureRecognizer] {
            g.delegate = c
            v.addGestureRecognizer(g)
        }
        c.panRecognizer = pan
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: TouchLayer
        weak var panRecognizer: UIPanGestureRecognizer?
        private var lastScale: CGFloat = 1
        private var lastPan: CGPoint = .zero

        init(_ p: TouchLayer) { parent = p }

        @objc func tap() { parent.onTap() }
        @objc func doubleTap() { parent.onDoubleTap() }

        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            switch g.state {
            case .began: lastScale = 1
            case .changed:
                parent.onPinch(g.scale / lastScale, 0, 0)
                lastScale = g.scale
            default: lastScale = 1
            }
        }

        @objc func pan(_ g: UIPanGestureRecognizer) {
            let t = g.translation(in: g.view)
            switch g.state {
            case .began: lastPan = .zero
            case .changed:
                parent.onPinch(1, t.x - lastPan.x, t.y - lastPan.y)
                lastPan = t
            default: lastPan = .zero
            }
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            if g === panRecognizer { return parent.canPan() || g.numberOfTouches >= 2 }
            return true
        }

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            // Pinch and drag together (move while zooming); taps stay separate.
            (g is UIPinchGestureRecognizer || g is UIPanGestureRecognizer)
                && (other is UIPinchGestureRecognizer || other is UIPanGestureRecognizer)
        }
    }
}

// MARK: - Cast to CarTV

/// Sends the video to CarTV (or another DLNA / UPnP screen). The sheet hangs off this button so it works on iOS 14.
struct CastButton: View {
    @EnvironmentObject var playback: PlaybackManager
    var onClose: () -> Void = {}
    var onOpen: () -> Void = {}
    @State private var open = false

    var body: some View {
        Button {
            onOpen()
            open = true
        } label: {
            Image(systemName: playback.castDevice != nil ? "tv.fill" : "tv")
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(playback.castDevice != nil ? Color.ice : .white)
                .frame(width: 44, height: 44)
                .bg(.black.opacity(0.45), Circle())
        }
        .sheet(isPresented: $open, onDismiss: onClose) {
            CastSheet { open = false }.environmentObject(playback)
        }
    }
}

struct CastSheet: View {
    @EnvironmentObject var playback: PlaybackManager
    let done: () -> Void
    @State private var searching = false
    @State private var found: [DLNADevice] = []
    @State private var searched = false

    var body: some View {
        NavigationView {
            List {
                if let dev = playback.castDevice {
                    Section(header: Text("Playing on")) {
                        Label(dev.name, systemImage: "tv.fill").foregroundColor(Color.ice)
                        Button {
                            playback.castBackToPhone()
                            done()
                        } label: {
                            Label("Play on this iPhone", systemImage: "iphone")
                        }
                    }
                }
                Section(header: Text("Screens"),
                        footer: Text("On CarTV, open Discover → Cast from an app so it shows “Waiting for an app to cast…”, then search again. "
                                     + "You can leave Ice while it plays. Live TV channels work too.")) {
                    if searching {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Looking for screens…").foregroundColor(.secondary)
                        }
                    } else if found.isEmpty && searched {
                        Text("No screens found.").foregroundColor(.secondary)
                    }
                    ForEach(found) { dev in
                        Button {
                            playback.castTo(dev)
                            done()
                        } label: {
                            HStack {
                                Label(dev.name, systemImage: "tv")
                                Spacer()
                                if playback.castDevice?.id == dev.id {
                                    Image(systemName: "checkmark").foregroundColor(Color.ice)
                                }
                            }
                        }
                        .foregroundColor(.primary)
                    }
                    Button("Search again") { search() }.disabled(searching)
                }
            }
            .listStyle(InsetGroupedListStyle())
            .navigationTitle("Cast")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { done() } }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .preferredColorScheme(.dark)
        .onAppear { search() }
    }

    private func search() {
        guard !searching else { return }
        searching = true
        Task { @MainActor in
            found = await DLNA.discover()
            searching = false
            searched = true
        }
    }
}
