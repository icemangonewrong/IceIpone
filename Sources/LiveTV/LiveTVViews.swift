import SwiftUI
import Combine

// The Live TV tab: a group picker (like "USA | NHL"), channel cards with what's on now, time left and
// what's next, search, sort, and the TV guide grid. Playlists (Xtream logins) are managed from here or Settings.

struct LiveTVView: View {
    @ObservedObject private var live = LiveTV.shared
    @EnvironmentObject var playback: PlaybackManager
    @AppStorage("iptvSort") private var sort = "number"
    @State private var group = LiveTV.shared.lastGroup
    @State private var search = ""
    @State private var searching = false
    @State private var guideMode = false
    @State private var showGroups = false
    @State private var showPlaylists = false
    @State private var shown: [LiveChannel] = []
    @State private var expanded: Set<String> = []
    @State private var now = Date()
    private let tick = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            if !live.configured {
                emptyState
            } else {
                header
                if searching {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                        TextField("Search channels", text: $search)
                            .disableAutocorrection(true)
                            .autocapitalization(.none)
                        if !search.isEmpty {
                            Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundColor(.secondary) }
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.08)))
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
                }
                if let err = live.error {
                    Text(err).font(.footnote).foregroundColor(.orange).padding(.horizontal, 16).padding(.bottom, 6)
                }
                if shown.isEmpty {
                    Spacer()
                    if live.loading { OrangeSpinner(size: 28) } else {
                        Text(search.isEmpty ? "No channels here" : "No channels match “\(search)”").foregroundColor(.secondary)
                    }
                    Spacer()
                } else if guideMode {
                    GuideGridView(channels: shown, now: now) { play($0) }
                } else {
                    channelList
                }
            }
        }
        .navigationBarHidden(true)
        .onAppear { live.refresh(); reload() }
        .onChange(of: group) { _ in live.lastGroup = group; search = ""; reload() }
        .onChange(of: sort) { _ in reload() }
        .onChange(of: search) { _ in reload() }
        .onChange(of: live.listVersion) { _ in reload() }
        .onReceive(tick) { now = $0 }
        .sheet(isPresented: $showGroups) {
            GroupsSheet(selected: $group).environmentObject(live)
        }
        .sheet(isPresented: $showPlaylists) {
            NavStack { PlaylistsView() }
        }
    }

    private func reload() {
        if group != LiveTV.favoritesID && group != LiveTV.recentID && group != LiveTV.allID
            && live.groupCounts[group] == nil && !live.channels.isEmpty {
            group = LiveTV.allID
        }
        shown = live.channelList(in: group, sort: sort, search: search)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            // the playlist's name, as you named it
            Text(live.active?.name ?? "Live TV")
                .font(.title2.bold())
                .lineLimit(1)
                .padding(.horizontal, 16)
                .padding(.top, 6)
            groupBar
        }
    }

    private var groupBar: some View {
        HStack(spacing: 10) {
            Button { showGroups = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: "sidebar.left").font(.system(size: 17, weight: .semibold))
                    Text(search.isEmpty ? live.groupName(group) : "Search").font(.headline).lineLimit(1)
                    Text("\(shown.count)").font(.subheadline).foregroundColor(.secondary)
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(Capsule().fill(Color.white.opacity(0.08)))
            }
            .plainButton()
            Spacer(minLength: 4)
            circle(searching ? "xmark" : "magnifyingglass") {
                searching.toggle()
                if !searching { search = "" }
            }
            circle("arrow.up.arrow.down") { sort = sort == "number" ? "name" : "number" }
            circle(guideMode ? "list.bullet" : "calendar") { guideMode.toggle() }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    private func circle(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 40, height: 40)
                .background(Circle().fill(Color.white.opacity(0.08)))
        }
        .plainButton()
    }

    private var channelList: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                ForEach(shown) { ch in
                    ChannelCard(channel: ch, now: now, expanded: expanded.contains(ch.id),
                                playing: playback.liveChannel?.id == ch.id,
                                onPlay: { play(ch) },
                                onExpand: {
                                    if expanded.contains(ch.id) { expanded.remove(ch.id) } else { expanded.insert(ch.id) }
                                    live.wantGuide([ch.id])
                                })
                        .onAppear { live.wantGuide([ch.id]) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 20)
        }
        .miniPlayerSpace()
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "antenna.radiowaves.left.and.right").font(.system(size: 46)).foregroundColor(Color.ice)
            Text("Live TV").font(.title.bold())
            Text("Add your IPTV playlist with the Xtream Codes details from your provider: server, username and password.")
                .multilineTextAlignment(.center).foregroundColor(.secondary).padding(.horizontal, 30)
            Button { showPlaylists = true } label: { Text("Add playlist").frame(maxWidth: 240) }
                .prominentButton().largeControl()
            Spacer()
        }
    }

    private func play(_ ch: LiveChannel) {
        let list = shown
        Task { await playback.playLive(ch, list: list) }
    }
}

/// One channel: logo and number, name, what's on now with time left and a progress bar, the description,
/// and (opened with the chevron) what's on later.
struct ChannelCard: View {
    @ObservedObject private var live = LiveTV.shared
    let channel: LiveChannel
    let now: Date
    let expanded: Bool
    let playing: Bool
    let onPlay: () -> Void
    let onExpand: () -> Void

    var body: some View {
        let pair = live.nowNext(channel.id)
        let cur = pair.0
        let nxt = pair.1
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 4) {
                    RemoteImage(url: channel.logoURL, contentMode: .fit) {
                        Text(String(channel.name.prefix(2)).uppercased())
                            .font(.headline).foregroundColor(.secondary)
                            .frame(width: 64, height: 44)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.08)))
                    }
                    .frame(width: 70, height: 46)
                    if channel.num > 0 {
                        Text("\(channel.num)").font(.caption.weight(.bold).monospacedDigit()).foregroundColor(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(channel.name).font(.headline).lineLimit(1)
                    if let cur {
                        HStack {
                            Text(cur.title).font(.subheadline.weight(.semibold)).foregroundColor(Color.ice).lineLimit(1)
                            Spacer(minLength: 6)
                            Text(LiveFormat.timeLeft(cur.left(now))).font(.caption.monospacedDigit()).foregroundColor(.secondary)
                        }
                        let desc = cur.desc.isEmpty ? (nxt.map { "Next \(LiveFormat.clock.string(from: $0.start)): \($0.title)" } ?? "") : cur.desc
                        if !desc.isEmpty {
                            Text(desc).font(.caption).foregroundColor(.secondary).lineLimit(2)
                        }
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.12))
                                Capsule().fill(Color.ice).frame(width: max(4, g.size.width * CGFloat(cur.progress(now))))
                            }
                        }
                        .frame(height: 4)
                    } else {
                        Text(live.hasGuide(channel.id) ? "No guide for this channel" : "Loading guide…")
                            .font(.subheadline).foregroundColor(.secondary)
                    }
                }
                VStack(spacing: 6) {
                    Button { live.toggleFavorite(channel.id) } label: {
                        Image(systemName: live.isFavorite(channel.id) ? "star.fill" : "star")
                            .foregroundColor(live.isFavorite(channel.id) ? Color.ice : .secondary)
                            .frame(width: 34, height: 34)
                    }
                    .borderlessButton()
                    Button(action: onExpand) {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .foregroundColor(.secondary)
                            .frame(width: 34, height: 34)
                    }
                    .borderlessButton()
                }
            }
            if expanded {
                let later = cur == nil ? Array(live.guideFor(channel.id).prefix(5)) : Array(live.guideFor(channel.id).dropFirst().prefix(5))
                VStack(alignment: .leading, spacing: 6) {
                    if later.isEmpty {
                        Text("Nothing more in the guide").font(.caption).foregroundColor(.secondary)
                    }
                    ForEach(later) { p in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(LiveFormat.clock.string(from: p.start)).font(.caption.monospacedDigit())
                                .foregroundColor(.secondary).frame(width: 70, alignment: .leading)
                            Text(p.title).font(.caption).lineLimit(1)
                        }
                    }
                }
                .padding(.leading, 82)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.white.opacity(0.06))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(playing ? Color.ice : Color.white.opacity(0.06), lineWidth: playing ? 1.5 : 1))
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onPlay)
    }
}

/// Channel groups: Favorites, Recently watched, All, then the provider's groups. Pin keeps a group at the top.
struct GroupsSheet: View {
    @EnvironmentObject var live: LiveTV
    @Environment(\.presentationMode) private var presentation
    @Binding var selected: String
    @State private var filter = ""

    var body: some View {
        NavStack {
            List {
                Section {
                    TextField("Find a group", text: $filter).disableAutocorrection(true)
                }
                Section(header: Text("Channel groups · \(live.active?.name ?? "")")) {
                    ForEach(rows, id: \.self) { id in
                        HStack {
                            Button {
                                selected = id
                                presentation.wrappedValue.dismiss()
                            } label: {
                                HStack {
                                    if id == LiveTV.favoritesID { Image(systemName: "star.fill") }
                                    Text(live.groupName(id))
                                        .foregroundColor(id == selected ? Color.ice : .primary)
                                    Spacer()
                                    let n = live.count(id)
                                    if n > 0 { Text("\(n)").foregroundColor(.secondary).font(.subheadline) }
                                }
                            }
                            .plainButton()
                            Button { live.togglePin(id) } label: {
                                Image(systemName: live.pinned.contains(id) ? "pin.fill" : "pin")
                                    .foregroundColor(live.pinned.contains(id) ? Color.ice : .secondary)
                                    .frame(width: 36, height: 30)
                            }
                            .borderlessButton()
                        }
                    }
                }
            }
            .navigationTitle("Groups")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { presentation.wrappedValue.dismiss() }
                }
            }
        }
    }

    private var rows: [String] {
        let f = filter.trimmingCharacters(in: .whitespaces).lowercased()
        let all = live.orderedGroups
        return f.isEmpty ? all : all.filter { live.groupName($0).lowercased().contains(f) }
    }
}

/// Guide grid: channels down the side, time across, shows as blocks. Tap a row to watch that channel.
struct GuideGridView: View {
    @ObservedObject private var live = LiveTV.shared
    let channels: [LiveChannel]
    let now: Date
    let onPlay: (LiveChannel) -> Void
    private let perMinute: CGFloat = 4
    private let rowH: CGFloat = 58
    private let sideW: CGFloat = 96
    private let hours = 8

    private var t0: Date {
        let t = now.timeIntervalSince1970
        return Date(timeIntervalSince1970: t - t.truncatingRemainder(dividingBy: 1800) - 1800)
    }

    var body: some View {
        let start = t0
        let width = CGFloat(hours * 60) * perMinute
        ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                // time header
                HStack(spacing: 0) {
                    Color.clear.frame(width: sideW, height: 30)
                    ForEach(0..<(hours * 2), id: \.self) { k in
                        Text(LiveFormat.clock.string(from: start.addingTimeInterval(Double(k) * 1800)))
                            .font(.caption2.weight(.semibold)).foregroundColor(.secondary)
                            .frame(width: 30 * perMinute, alignment: .leading)
                    }
                }
                ForEach(channels) { ch in
                    row(ch, start: start, width: width)
                        .onAppear { live.wantGuide([ch.id], limit: 24) }
                }
            }
            .overlayCompat(alignment: .topLeading) {
                // the "now" line
                Rectangle().fill(Color.ice).frame(width: 2)
                    .offset(x: sideW + CGFloat(now.timeIntervalSince(start) / 60) * perMinute)
                    .allowsHitTesting(false)
            }
        }
        .miniPlayerSpace()
    }

    private func row(_ ch: LiveChannel, start: Date, width: CGFloat) -> some View {
        let progs = live.guideFor(ch.id)
        let end = start.addingTimeInterval(Double(hours) * 3600)
        return HStack(spacing: 0) {
            VStack(spacing: 2) {
                RemoteImage(url: ch.logoURL, contentMode: .fit) {
                    Text(String(ch.name.prefix(2)).uppercased()).font(.caption.bold()).foregroundColor(.secondary)
                }
                .frame(width: 60, height: 28)
                Text(ch.num > 0 ? "\(ch.num)" : ch.name).font(.caption2).foregroundColor(.secondary).lineLimit(1)
            }
            .frame(width: sideW, height: rowH)
            .background(Color.white.opacity(0.04))
            ZStack(alignment: .topLeading) {
                Color.clear.frame(width: width, height: rowH)
                if progs.isEmpty {
                    Text(live.hasGuide(ch.id) ? "No guide" : "Loading…").font(.caption).foregroundColor(.secondary)
                        .padding(.leading, 10).frame(height: rowH)
                }
                ForEach(progs.filter { $0.end > start && $0.start < end }) { p in
                    let x = CGFloat(max(0, p.start.timeIntervalSince(start)) / 60) * perMinute
                    let w = CGFloat(min(end, p.end).timeIntervalSince(max(start, p.start)) / 60) * perMinute
                    let onNow = p.start <= now && now < p.end
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.title).font(.caption.weight(.semibold)).lineLimit(1)
                        Text("\(LiveFormat.clock.string(from: p.start)) – \(LiveFormat.clock.string(from: p.end))")
                            .font(.caption2).foregroundColor(.secondary).lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .frame(width: max(4, w - 4), height: rowH - 8, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(onNow ? Color.ice.opacity(0.28) : Color.white.opacity(0.07)))
                    .offset(x: x + 2, y: 4)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onPlay(ch) }
    }
}

/// IPTV playlists: tap one to open it, its circle to make it the active one; add, edit or remove.
struct PlaylistsView: View {
    @ObservedObject private var live = LiveTV.shared
    @State private var editing: LivePlaylist?
    @State private var adding = false

    var body: some View {
        List {
            Section(header: Text("Playlists"), footer: Text("Ice shows one playlist at a time. Tap the circle to make a playlist active, or the playlist to edit it.")) {
                ForEach(live.playlists) { p in
                    HStack(spacing: 12) {
                        Button { if p.id != live.active?.id { live.use(p.id) } } label: {
                            Image(systemName: p.id == live.active?.id ? "checkmark.circle.fill" : "circle")
                                .font(.title2).foregroundColor(p.id == live.active?.id ? Color.ice : .secondary)
                        }
                        .borderlessButton()
                        Button { editing = p } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.name).foregroundColor(.primary)
                                let n = live.channelCount(p.id)
                                Text("Xtream Codes" + (n.map { " · \($0) channels" } ?? ""))
                                    .font(.caption).foregroundColor(Color.ice)
                            }
                        }
                        .plainButton()
                    }
                }
                .onDelete { idx in
                    for i in idx { live.remove(live.playlists[i].id) }
                }
                Button { adding = true } label: { Label("Add Playlist", systemImage: "plus.circle.fill") }
            }
        }
        .navigationTitle("Live TV")
        .sheet(isPresented: $adding) { NavStack { PlaylistForm(existing: nil) } }
        .sheet(item: $editing) { p in NavStack { PlaylistForm(existing: p) } }
    }
}

struct PlaylistForm: View {
    @Environment(\.presentationMode) private var presentation
    let existing: LivePlaylist?
    @State private var name = ""
    @State private var server = ""
    @State private var user = ""
    @State private var pass = ""
    @State private var busy = false
    @State private var message: String?
    @AppStorage("iptvAutocorrect") private var autocorrect = true

    var body: some View {
        Form {
            Section(header: Text("Xtream Codes"), footer: Text("The details your provider sent: the server address (with its port), username and password.")) {
                TextField("Name (e.g. arc)", text: $name)
                TextField("Server, e.g. http://provider.com:8080", text: $server)
                    .keyboardType(.URL).autocapitalization(.none).disableAutocorrection(true)
                TextField("Username", text: $user).autocapitalization(.none).disableAutocorrection(true)
                SecureField("Password", text: $pass)
            }
            Section(footer: Text("If signing in fails, Ice tries the address without extra parts after the port, and with https:// instead of http:// (or the other way round). You can also paste a whole playlist link into Server: the username and password are taken from it.")) {
                Toggle("Correct the address automatically", isOn: $autocorrect)
            }
            if let message {
                Section { Text(message).foregroundColor(.secondary) }
            }
            Section {
                Button {
                    save()
                } label: {
                    HStack {
                        if busy { OrangeSpinner(size: 16) }
                        Text(existing == nil ? "Sign in and add" : "Sign in and save")
                    }
                }
                .disabled(busy || server.isEmpty || user.isEmpty || pass.isEmpty)
            }
        }
        .navigationTitle(existing == nil ? "Add Playlist" : "Edit Playlist")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { presentation.wrappedValue.dismiss() } }
        }
        .onAppear {
            if let e = existing, name.isEmpty { name = e.name; server = e.server; user = e.user; pass = e.pass }
        }
        .onChange(of: server) { text in
            // A whole playlist link pasted into Server: take the username and password from it.
            if let link = XtreamAddress.splitLink(text), text.contains("username=") {
                server = link.server
                user = link.user
                pass = link.pass
                message = "Took the username and password from the link."
            }
        }
    }

    private func save() {
        busy = true
        message = "Signing in…"
        Task { @MainActor in
            do {
                let note = try await LiveTV.shared.savePlaylist(name: name, server: server, user: user, pass: pass,
                                                                id: existing?.id, autocorrect: autocorrect)
                busy = false
                if note.isEmpty {
                    presentation.wrappedValue.dismiss()
                } else {
                    message = note + ". Signed in."
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    presentation.wrappedValue.dismiss()
                }
            } catch {
                busy = false
                message = error.localizedDescription
            }
        }
    }
}
