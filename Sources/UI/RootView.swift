import SwiftUI

struct RootView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var playback: PlaybackManager
    @AppStorage(Accent.key) private var accentHex = Accent.defaultHex
    @State private var tab = RootView.startTab

    /// The tab picked in Settings (Live TV only when a playlist is set up). Numbers are the tags in MainTabs.
    private static var startTab: Int {
        switch UserDefaults.standard.string(forKey: "startTab") ?? "home" {
        case "livetv": return LiveTV.shared.configured ? 5 : 0
        case "discover": return 4
        case "libraries": return 1
        case "settings": return 3
        default: return 0
        }
    }

    var body: some View {
        Group {
            if !app.isSignedIn {
                SignInView()
            } else if app.server == nil {
                NavStack { ServerPickerView() }
            } else {
                MainTabs(selection: $tab)
            }
        }
        // Rebuild the screens when the accent color changes so everything picks it up.
        .id(accentHex)
        .preferredColorScheme(.dark)
        .iceTint(Color(hex: accentHex))
        .fullScreenCover(isPresented: Binding(
            get: { playback.showPlayerUI },
            set: { shown in if !shown { playback.minimize() } }
        )) {
            PlayerScreen()
                .environmentObject(app)
                .environmentObject(playback)
        }
    }
}

struct MainTabs: View {
    @Binding var selection: Int
    @EnvironmentObject var playback: PlaybackManager

    private var miniShown: Bool { playback.isActive && !playback.showPlayerUI }

    var body: some View {
        tabs
            // The mini player sits just above the tab bar while something is paused/playing in the background.
            .overlayCompat(alignment: .bottom) {
                if miniShown {
                    MiniPlayer()
                        .padding(.horizontal, 8)
                        .padding(.bottom, MiniPlayer.tabBarClearance)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.25), value: miniShown)
            .onAppear { IMDbRatings.shared.start() }
    }

    private var tabs: some View {
        TabView(selection: $selection) {
            NavStack { HomeView() }.miniPlayerSpace()
                .tabItem { Label("Home", systemImage: "house") }.tag(0)
            NavStack { LiveTVView() }
                .tabItem { Label("Live TV", systemImage: "antenna.radiowaves.left.and.right") }.tag(5)
            NavStack { DiscoverView() }.miniPlayerSpace()
                .tabItem { Label("Discover", systemImage: "safari") }.tag(4)
            NavStack { LibrariesView() }.miniPlayerSpace()
                .tabItem { Label("Libraries", systemImage: "square.grid.2x2") }.tag(1)
            NavStack { SettingsView() }.miniPlayerSpace()
                .tabItem { Label("Settings", systemImage: "gear") }.tag(3)
        }
    }
}

// MARK: - Sign in

struct SignInView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Image("Logo")
                .resizable()
                .frame(width: 140, height: 140)
                .clipShape(RoundedRectangle(cornerRadius: 32, style: .continuous))
            Text("Ice").font(.largeTitle.bold())
            Text("Sign in with your Plex account. Safari will open; approve the sign-in, then come back here.")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
                .padding(.horizontal, 32)
            Button {
                Task { await app.signIn() }
            } label: {
                if app.signInInProgress {
                    HStack { OrangeSpinner(size: 18); Text("Waiting for Plex…") }
                        .frame(maxWidth: .infinity)
                } else {
                    Text("Sign in with Plex").frame(maxWidth: .infinity)
                }
            }
            .prominentButton()
            .iceTint(Color.ice)
            .largeControl()
            .disabled(app.signInInProgress)
            .padding(.horizontal, 32)
            if let err = app.errorMessage {
                Text(err).foregroundColor(.red).font(.footnote)
            }
            Spacer()
        }
    }
}

// MARK: - Server picker

struct ServerPickerView: View {
    @EnvironmentObject var app: AppState
    @State private var servers: [PlexResource] = []
    @State private var loading = true
    @State private var connectingID: String?
    @State private var error: String?

    var body: some View {
        List {
            if loading {
                HStack { OrangeSpinner(size: 18); Text("Finding your servers…") }
            }
            ForEach(servers) { server in
                Button {
                    Task { await connect(server) }
                } label: {
                    HStack {
                        Image(systemName: "server.rack")
                        VStack(alignment: .leading) {
                            Text(server.name).font(.headline)
                            Text(server.owned == true ? "Your server" : "Shared with you")
                                .font(.caption).foregroundColor(.secondary)
                        }
                        Spacer()
                        if connectingID == server.id { OrangeSpinner(size: 18) }
                    }
                }
                .disabled(connectingID != nil)
            }
            if let error {
                Text(error).foregroundColor(.red)
            }
            Section {
                Button(action: { app.signOut() }) { Text("Sign out").foregroundColor(.red) }
            }
        }
        .navigationTitle("Choose server")
        .taskCompat { await load() }
        .refreshableCompat { await load() }
    }

    private func load() async {
        loading = true
        error = nil
        do {
            servers = try await app.client.servers()
            if servers.isEmpty { error = "No servers found on this Plex account." }
        } catch {
            if isCancellation(error) { return }
            self.error = error.localizedDescription
        }
        loading = false
    }

    private func connect(_ server: PlexResource) async {
        connectingID = server.id
        defer { connectingID = nil }
        do {
            let saved = try await app.client.connect(to: server)
            app.saveServer(saved)
            await app.refreshHome()
        } catch {
            if isCancellation(error) { return }
            self.error = error.localizedDescription
        }
    }
}
