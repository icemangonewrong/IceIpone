import UIKit
import SwiftUI

/// Search results for Home's pull-down search: your library, people, and (from Seerr) what you can request.
struct SearchResultsList: View {
    @EnvironmentObject var app: AppState
    let query: String
    @State private var searched = ""
    @State private var results: [PlexItem] = []
    @State private var searching = false
    @State private var others: [SeerrResult] = []
    @State private var othersNote: String?
    @State private var people: [SeerrPerson] = []

    var body: some View {
        List {
            Section {
                ForEach(results) { item in
                    NavigationLink(destination: ItemDetailView(item: item)) { SearchRow(item: item) }
                }
            }
            if !people.isEmpty {
                Section(header: Text("People")) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 10) {
                            ForEach(people, id: \.uid) { p in
                                NavigationLink(destination: PersonView(personID: p.id, name: p.name)) {
                                    CastCard(person: p, width: 92)
                                }
                                .plainButton()
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            if !others.isEmpty || othersNote != nil {
                Section(header: Text("From Seerr · request what you don't have")) {
                    if let note = othersNote {
                        Text(note).font(.footnote).foregroundColor(.secondary)
                    }
                    ForEach(others) { r in
                        NavigationLink(destination: seerrDestination(r)) { SeerrRow(result: r) }
                    }
                }
            }
        }
        .overlayCompat {
            if searching { OrangeSpinner() }
            else if !query.isEmpty && results.isEmpty && others.isEmpty && othersNote == nil {
                Text("No results").foregroundColor(.secondary)
            }
        }
        .taskCompat(id: query) {
            let text = query.trimmingCharacters(in: .whitespaces)
            guard text.count >= 2 else { results = []; others = []; people = []; othersNote = nil; searched = ""; return }
            // Coming back from a result's page: keep what's shown (and where it's scrolled to).
            if text == searched { return }
            try? await Task.sleep(nanoseconds: 400_000_000) // wait for typing to pause
            if Task.isCancelled { return }
            searching = true
            async let plex = (try? await app.client.search(text)) ?? []
            var seerrFound: [SeerrResult] = []
            var note: String?
            var foundPeople: [SeerrPerson] = []
            if let sr = seerr(app) {
                foundPeople = Array(((try? await sr.searchPeople(text)) ?? []).sorted { ($0.photo != nil ? 0 : 1) < ($1.photo != nil ? 0 : 1) }.prefix(12))
                do {
                    seerrFound = try await sr.search(text)
                } catch {
                    note = "Couldn't search Seerr: \(error.localizedDescription)"
                }
            }
            let found = await plex
            // Things in Plex that showed up in the results above are left out below. Anything Seerr knows is in the
            // library but Plex's search missed stays (opens the library page to play).
            // Newest first (library and Seerr alike).
            let shown = found.filter { !app.isExcluded($0) }.sorted { releaseKey($0) > releaseKey($1) }
            let keys = Set(shown.map { $0.ratingKey.value })
            let tmdb = Set(shown.compactMap { i in i.tmdbID.map { "\(i.type ?? ""):\($0)" } })
            let names = Set(shown.map { "\(($0.title ?? "").lowercased())|\($0.year.map { String($0) } ?? "")" })
            seerrFound = seerrFound.filter { r in
                guard r.status == SeerrClient.available else { return true }
                if let rk = r.ratingKey, keys.contains(rk) { return false }
                if tmdb.contains("\(r.kind == "movie" ? "movie" : "show"):\(r.id)") { return false }
                return !names.contains("\(r.title.lowercased())|\(r.year)")
            }
            if seerrFound.isEmpty && note == nil && seerr(app) != nil { note = "Nothing else found." }
            seerrFound.sort { ($0.date.isEmpty ? "0000" : $0.date) > ($1.date.isEmpty ? "0000" : $1.date) }
            if !Task.isCancelled {
                searched = text
                results = shown
                others = seerrFound
                othersNote = note
                people = foundPeople
            }
            searching = false
        }
    }
}

/// Sort key for "newest first": the release / air date, or the year.
func releaseKey(_ i: PlexItem) -> String {
    if let d = i.originallyAvailableAt, !d.isEmpty { return d }
    return i.year.map { "\($0)-00-00" } ?? "0000"
}

struct SeerrRow: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var playback: PlaybackManager
    @ObservedObject private var extras = SeerrExtras.shared
    @ObservedObject private var ratings = IMDbRatings.shared
    let result: SeerrResult

    var body: some View {
        let e = extras.get(result)
        HStack(spacing: 12) {
            RemoteImage(url: result.poster) { Color.white.opacity(0.08) }
                .frame(width: 50, height: 75)
                .clipShape(RoundedRectangle(cornerRadius: 5))
            VStack(alignment: .leading, spacing: 3) {
                Text(result.title).font(.headline)
                Text([result.year, e?.cert ?? "", result.kindText, result.statusText ?? ""].filter { !$0.isEmpty }
                        .joined(separator: " · "))
                    .font(.caption).foregroundColor(.secondary)
                if let s = ratings.rating(e?.imdb) { IMDbBadge(score: s, size: 10) }
            }
            Spacer(minLength: 0)
            if result.mark == "lib" {
                // In the library (Plex's own search missed it): play right here.
                Button {
                    Task { @MainActor in if let it = await findInLibrary(app, result) { await playFromLibrary(app, playback, it) } }
                } label: {
                    Image(systemName: "play.fill").font(.system(size: 15, weight: .bold)).foregroundColor(.black)
                        .frame(width: 36, height: 36).background(Circle().fill(Color.ice))
                }
                .buttonStyle(BorderlessButtonStyle())
            }
        }
        .onAppear { extras.want(result, seerr(app)) }
    }
}

struct SearchRow: View {
    let item: PlexItem

    var body: some View {
        HStack(spacing: 12) {
            PosterImage(path: item.posterPath, width: 50)
            VStack(alignment: .leading) {
                Text(item.type == "episode" ? (item.title ?? "") : item.displayTitle).font(.headline)
                Text(item.type == "episode" ? "\(item.displayTitle) · \(item.displaySubtitle ?? "")"
                                            : (item.displaySubtitle ?? (item.type ?? "")))
                    .font(.caption).foregroundColor(.secondary)
            }
        }
    }
}

struct SettingsView: View {
    @AppStorage("wheelTest") private var wheelTest = false
    @AppStorage("startTab") private var startTab = "home"
    @EnvironmentObject var app: AppState
    @State private var crashNote: String? = CrashNote.last

    var body: some View {
        Form {
            if let crash = crashNote {
                Section(header: Text("Last crash"), footer: Text("Saved when Ice last crashed. Send a screenshot of this to fix it.")) {
                    Text(crash).font(.system(size: 11, design: .monospaced)).lineLimit(14).selectableText()
                    Button(action: { CrashNote.clear(); crashNote = nil }) { Text("Clear").foregroundColor(.red) }
                }
            }

            Section(header: Text("Server")) {
                HStack {
                    Text("Connected to")
                    Spacer()
                    Text(app.server?.name ?? "—").foregroundColor(.secondary)
                }
                if let url = app.server?.baseURL {
                    Text(url).font(.caption).foregroundColor(.secondary).selectableText()
                }
                Button("Change server") { app.forgetServer() }
            }

            Section(header: Text("Live TV"), footer: Text("Your IPTV playlists (Xtream Codes logins). One is shown at a time.")) {
                NavigationLink(destination: PlaylistsView()) {
                    HStack {
                        Text("Playlists")
                        Spacer()
                        Text(LiveTV.shared.active?.name ?? "None").foregroundColor(.secondary)
                    }
                }
            }

            Section(header: Text("Start screen"), footer: Text("The tab Ice opens on.")) {
                Picker("Open Ice on", selection: $startTab) {
                    Text("Home").tag("home")
                    Text("Live TV").tag("livetv")
                    Text("Discover").tag("discover")
                    Text("Libraries").tag("libraries")
                    Text("Settings").tag("settings")
                }
            }

            Section(header: Text("Accent color"), footer: Text("Used for buttons, progress bars, the loading circle and highlights.")) {
                AccentPicker()
            }

            Section(header: Text("Libraries"), footer: Text("Hidden libraries are left out of Home, Continue Watching, Libraries and Search.")) {
                ForEach(app.sections) { section in
                    Toggle(section.title, isOn: Binding(
                        get: { !app.excludedSections.contains(section.key) },
                        set: { show in
                            if show { app.excludedSections.remove(section.key) }
                            else { app.excludedSections.insert(section.key) }
                        }
                    ))
                }
            }

            Section(header: Text("Buffering"), footer: Text("How much video to download ahead so it keeps playing through dead spots. It's saved on the phone's storage (not memory). Also keeps loading while paused, so you can pause before a known dead zone and let it fill up. \"Whole video\" loads all of it, as far as the phone's free storage allows; it uses the data for the whole video even if you stop early.")) {
                Picker("Load ahead", selection: $app.bufferMinutes) {
                    ForEach(AppState.bufferChoices, id: \.self) { m in
                        Text(m == 0 ? "Whole video" : "\(m) min").tag(m)
                    }
                }
            }

            KeepVideoSection()

            RatingsSettingsSection()
            Section(header: Text("Player"), footer: Text("When this is off, tapping the video just shows or hides the controls.")) {
                Toggle("Pause when the screen is tapped", isOn: $app.tapToPause)
            }

            if VideoEngine.hasPiP {
                Section(header: Text("Picture in picture"), footer: Text("The video keeps playing in a small window when you leave Ice. The button in the player does the same any time. A change counts from the next video.")) {
                    Toggle("Start when I leave Ice", isOn: $app.autoPiP)
                }
            }

            Section(header: Text("Zoom"), footer: Text("Double tap the video to zoom in steps (a 4th double tap goes back to normal). Pinch to zoom further and drag to move it.")) {
                EmptyView()
            }

            Section(header: Text("Audio delay"), footer: Text("Set from the player's audio delay button. Each Bluetooth device (like your truck) keeps its own setting and it's used automatically when that device is connected.")) {
                if app.audioDelays.isEmpty {
                    Text("No devices adjusted yet").foregroundColor(.secondary)
                }
                ForEach(app.audioDelays.keys.sorted(), id: \.self) { device in
                    HStack {
                        Text(device)
                        Spacer()
                        let ms = app.audioDelays[device] ?? 0
                        Text("\(ms > 0 ? "+" : "")\(ms) ms").foregroundColor(.secondary)
                        Button("Reset") { app.audioDelays[device] = nil }
                            .borderlessButton()
                            .iceTint(Color.ice)
                    }
                }
            }

            Section(header: Text("Car screen"), footer: Text("Applies when video shows on the CarPlay screen. Uses your location to tell when the vehicle is moving.")) {
                Toggle("Pause video when moving", isOn: $app.pauseWhenMoving)
            }

            Section(header: Text("Steering wheel test"), footer: Text("While on, every button signal the car or lock screen sends is written to the log (tap, hold and release) and the episode buttons only log instead of switching episodes. Start a video, press and hold each wheel button once, then share the log. Turn it off afterwards.")) {
                Toggle("Log every wheel button", isOn: $wheelTest)
                    .onChange(of: wheelTest) { _ in PlaybackManager.shared.applyRemoteMode() }
            }

            Section {
                Button(action: { app.signOut() }) { Text("Sign out").foregroundColor(.red) }
            }

            SeerrSettingsSection()
            ReplaceSettingsSection()

            Section(header: Text("Log file"), footer: Text("Ice keeps a log of what the player does: freezes, reconnects, pausing, connection drops. If something goes wrong, share it (Messages, Mail, Files) and send it in.")) {
                Button("Share log file") { shareLog() }
            }
            Section(header: Text("About"), footer: Text("The newest build number is shown on the download page.")) {
                Text("Ice for iPhone  ·  build \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?")")
                Button("Check for updates") {
                    if let url = URL(string: "https://github.com/icemangonewrong/IceIpone/releases/latest") {
                        UIApplication.shared.open(url)
                    }
                }
            }
        }
        .navigationTitle("Settings")
        .onChange(of: app.excludedSections) { _ in
            Task { await app.refreshHome() }
        }
    }
}


struct SeerrSettingsSection: View {
    @EnvironmentObject var app: AppState
    @State private var url = SeerrClient.savedURL
    @State private var result = ""

    var body: some View {
        Section(header: Text("Requests (Seerr)"),
                footer: Text("Search shows everything, not just your library, and lets you request what's missing through Seerr. Ice signs in with your Plex account. Over WireGuard, the address is usually http://10.66.66.1:5056.")) {
            TextField("http://10.66.66.1:5056", text: $url, onCommit: { SeerrClient.savedURL = url })
                .keyboardType(.URL)
                .autocapitalization(.none)
                .disableAutocorrection(true)
            Button("Test connection") {
                SeerrClient.savedURL = url
                guard let sr = SeerrClient(url: url, plexToken: app.token) else { result = "Enter the address first."; return }
                result = "Checking…"
                Task { @MainActor in
                    do { result = "Connected as \(try await sr.test())" } catch { result = error.localizedDescription }
                }
            }
            if !result.isEmpty { Text(result).font(.footnote).foregroundColor(.secondary) }
        }
        .onDisappear { SeerrClient.savedURL = url }
    }
}


struct ReplaceSettingsSection: View {
    @EnvironmentObject var app: AppState
    @AppStorage("radarrUrl") private var radarrUrl = ""
    @AppStorage("radarrKey") private var radarrKey = ""
    @AppStorage("sonarrUrl") private var sonarrUrl = ""
    @AppStorage("sonarrKey") private var sonarrKey = ""
    @State private var result = ""

    var body: some View {
        Section(header: Text("Replace copies (Radarr / Sonarr)"),
                footer: Text("\"Replace copy…\" on a movie or episode deletes a bad file, blocklists it and gets another. Ice gets the Radarr and Sonarr addresses and keys from Seerr; fill these in only if that doesn't work.")) {
            TextField("Radarr address (from Seerr)", text: $radarrUrl)
                .keyboardType(.URL).autocapitalization(.none).disableAutocorrection(true)
            SecureField("Radarr API key (from Seerr)", text: $radarrKey)
            TextField("Sonarr address (from Seerr)", text: $sonarrUrl)
                .keyboardType(.URL).autocapitalization(.none).disableAutocorrection(true)
            SecureField("Sonarr API key (from Seerr)", text: $sonarrKey)
            Button("Test") {
                Arr.forget()
                result = "Checking…"
                Task { @MainActor in
                    let found = await Arr.servers(seerr: seerr(app))
                    result = found.isEmpty ? "None found. Check Seerr, or fill these in."
                        : found.map { "\($0.name) at \($0.base)" }.joined(separator: ", ")
                }
            }
            if !result.isEmpty { Text(result).font(.footnote).foregroundColor(.secondary) }
        }
    }
}


extension SettingsView {
    func shareLog() {
        let files = IceLog.filesToShare()
        guard !files.isEmpty else { return }
        let vc = UIActivityViewController(activityItems: files, applicationActivities: nil)
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) ?? UIApplication.shared.connectedScenes.first as? UIWindowScene,
              var top = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController ?? scene.windows.first?.rootViewController
        else { return }
        while let next = top.presentedViewController { top = next }
        vc.popoverPresentationController?.sourceView = top.view
        top.present(vc, animated: true)
    }
}


/// Settings: keep downloaded video on the phone until it's watched.
struct KeepVideoSection: View {
    @State private var gb = VideoStore.limitGB
    @State private var used: Int64 = 0

    var body: some View {
        Section(header: Text("Keep downloaded video"),
                footer: Text("Whatever's been downloaded stays on the phone until you've watched it, so closing and reopening a video (even after closing the app) doesn't download it again. Over the limit, the videos played longest ago are deleted first. Using \(String(format: "%.1f", Double(used) / 1e9)) GB now.")) {
            Picker("Keep", selection: $gb) {
                ForEach(VideoStore.choices, id: \.self) { g in
                    Text(g == 0 ? "Off" : "Up to \(g) GB").tag(g)
                }
            }
            .onChange(of: gb) { g in
                VideoStore.limitGB = g
                if g == 0 { VideoStore.clear() }
                refresh()
            }
            Button("Delete saved video") { VideoStore.clear(); refresh() }
        }
        .onAppear { refresh() }
    }

    private func refresh() {
        DispatchQueue.global(qos: .utility).async {
            let n = VideoStore.usageBytes()
            DispatchQueue.main.async { used = n }
        }
    }
}
