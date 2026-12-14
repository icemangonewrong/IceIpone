import SwiftUI

/// "Replace this copy…": deletes a bad copy, blocklists it in Radarr/Sonarr and gets another (search, or one you
/// pick). Nothing happens until you confirm; it first shows exactly which file goes and which download gets
/// blocklisted (or that it can't be traced, so nothing will be).
struct ReplaceView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var playback: PlaybackManager
    @Environment(\.presentationMode) private var presentation
    let item: PlexItem

    private enum Stage { case loading(String), failed(String), plan, picking, working, done }
    @State private var stage: Stage = .loading("Looking it up in Radarr / Sonarr…")
    @State private var target: ArrTarget?
    @State private var releases: [ArrRelease] = []
    @State private var confirming = false
    @State private var pick: ArrRelease?
    @State private var steps: [String] = []
    @State private var state = ""
    @State private var stopped: String?
    @State private var ready = false
    @State private var started = Date()

    var body: some View {
        NavigationView {
            content
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .navigationBarTitleDisplayMode(.inline)
                .navigationTitle("Replace this copy")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(isDone ? "Close" : "Cancel") { presentation.wrappedValue.dismiss() }
                    }
                }
        }
        .preferredColorScheme(.dark)
        .taskCompat { await lookUp() }
        .alert(isPresented: $confirming) {
            let t = target
            let lines = ["Delete: \(t?.fileName ?? "")",
                         t?.grab != nil ? "Blocklist: \(t?.release ?? "")" : "Blocklist: nothing (its download can't be traced)",
                         pick.map { "Then grab: \($0.title)" } ?? "Then: search for another copy"]
            return Alert(title: Text("Are you sure?"),
                         message: Text(lines.joined(separator: "\n") + "\n\nThe file is deleted right away. This can't be undone."),
                         primaryButton: .destructive(Text("Replace")) { Task { await run() } },
                         secondaryButton: .cancel { pick = nil })
        }
    }

    private var isDone: Bool { if case .done = stage { return true }; if case .failed = stage { return true }; return false }

    @ViewBuilder private var content: some View {
        switch stage {
        case .loading(let text):
            VStack(spacing: 14) {
                OrangeSpinner(size: 40)
                Text(text).foregroundColor(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let msg):
            Text(msg)
        case .plan:
            plan
        case .picking:
            pickList
        case .working:
            VStack(spacing: 14) { OrangeSpinner(size: 40); Text("Working…").foregroundColor(.secondary) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .done:
            result
        }
    }

    @ViewBuilder private var plan: some View {
        if let t = target {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(t.title).font(.title3.bold())
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(t.arr.name) has this file:").font(.subheadline.bold())
                        Text(t.fileName).font(.subheadline)
                    }
                    if t.grab != nil {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("It came from this download, which will be blocklisted so it's never grabbed again:")
                                .font(.subheadline.bold())
                            Text(t.release).font(.subheadline)
                        }
                        if t.grabCount > 1 {
                            Text("That download was a pack of \(t.grabCount) episodes. Only this episode's file is deleted; the others stay. The pack won't be used again.")
                                .font(.subheadline).foregroundColor(.secondary)
                        }
                    } else {
                        Text("Can't blocklist it: \(t.note) Ice can still delete it and get another copy, but the same one could come back.")
                            .font(.subheadline).foregroundColor(Color.ice)
                    }
                    Text("Then Ice gets another copy: search automatically (best copy that isn't blocklisted), or pick one from what the indexers have.")
                        .font(.subheadline).foregroundColor(.secondary)
                    Button { pick = nil; confirming = true } label: {
                        Text("Replace (search automatically)").frame(maxWidth: .infinity)
                    }
                    .prominentButton().iceTint(Color.ice)
                    Button { Task { await search() } } label: { Text("Pick a copy…").frame(maxWidth: .infinity) }
                        .borderedButton().iceTint(.gray)
                }
            }
        }
    }

    private var pickList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Tap a copy to use it. Greyed out: blocklisted, or the copy you have now.")
                .font(.footnote).foregroundColor(.secondary)
            List(releases) { r in
                Button {
                    guard !r.blocked, !r.same else { return }
                    pick = r
                    confirming = true
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(r.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                        Text([r.quality, Arr.sizeText(r.size), r.indexer, r.age].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundColor(.secondary)
                        if !r.notes.isEmpty { Text(r.notes).font(.caption).foregroundColor(Color.ice) }
                    }
                    .opacity(r.blocked || r.same ? 0.4 : 1)
                }
                .disabled(r.blocked || r.same)
            }
            .listStyle(PlainListStyle())
            Button("Back") { stage = .plan }.borderedButton().iceTint(.gray)
        }
    }

    private var result: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let stopped {
                    Text("Stopped: \(stopped)").foregroundColor(Color.ice)
                }
                if !steps.isEmpty {
                    Text("Done:").font(.headline)
                    ForEach(steps, id: \.self) { s in Text("• " + s).font(.subheadline) }
                }
                if !state.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        if !ready && stopped == nil { OrangeSpinner(size: 16) }
                        Text(state).font(.subheadline)
                    }
                    .padding(.top, 6)
                }
                if stopped == nil && !ready {
                    Text("You can close this; Radarr/Sonarr carry on without it.").font(.footnote).foregroundColor(.secondary)
                }
                if ready {
                    Button { presentation.wrappedValue.dismiss(); Task { await playback.play(item) } } label: {
                        Text("Play").frame(maxWidth: .infinity)
                    }
                    .prominentButton().iceTint(Color.ice)
                }
            }
        }
    }

    // MARK: - Work

    private func lookUp() async {
        var show: PlexItem?
        if item.type == "episode", let sk = item.grandparentRatingKey?.value {
            show = try? await app.client.metadata(sk)
        }
        do {
            let t = try await Arr.find(item, show: show, seerr: seerr(app))
            target = t
            IceLog.info("Replace: \(t.arr.name) · \(t.title) · file \(t.fileName) · from \(t.release.isEmpty ? "(not found: \(t.note))" : t.release) · \(t.grabCount) episode(s) in that download")
            stage = .plan
        } catch {
            IceLog.info("Replace: \(error.localizedDescription)")
            stage = .failed(error.localizedDescription)
        }
    }

    private func search() async {
        guard let t = target else { return }
        stage = .loading("Searching the indexers… (this can take a couple of minutes)")
        do {
            releases = try await Arr.releases(t)
            stage = releases.isEmpty ? .failed("The indexers had no copies of this.") : .picking
        } catch {
            stage = .failed("Search failed: \(error.localizedDescription)")
        }
    }

    private func run() async {
        guard let t = target else { return }
        stage = .working
        started = Date()
        do {
            steps = try await Arr.replace(t, pick: pick)
            state = "Waiting for a copy to be grabbed…"
            stage = .done
            await watch(t)
        } catch {
            IceLog.info("Replace failed: \(error.localizedDescription)")
            stopped = error.localizedDescription
            stage = .done
        }
    }

    /// Every 10 s for up to 20 minutes: grabbed → imported, then tidy Plex.
    private func watch(_ t: ArrTarget) async {
        while Date().timeIntervalSince(started) < 20 * 60 {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            let st = await Arr.status(t, since: started)
            if st.hasPrefix("Ready") {
                state = st + "\nTidying up Plex…"
                let note = await Arr.tidyPlex(app.client, key: item.ratingKey.value, goneName: t.fileName)
                state = st + "\n" + note
                ready = true
                return
            }
            if st.hasPrefix("Grabbed") { state = st + "\nWaiting for it to be imported…" }
        }
        state = "No new copy after 20 minutes. Check Radarr/Sonarr (it may have found nothing)."
    }
}

/// "Replace copy…" button for the movie/episode page.
struct ReplaceButton: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var playback: PlaybackManager
    let item: PlexItem
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath")
                Text("Replace copy…")
            }
            .font(.subheadline.weight(.semibold))
        }
        .borderedButton()
        .iceTint(.gray)
        .sheet(isPresented: $open) { ReplaceView(item: item).environmentObject(app).environmentObject(playback) }
    }
}
