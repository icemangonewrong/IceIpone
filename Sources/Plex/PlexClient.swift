import Foundation
import Network

enum PlexError: LocalizedError {
    case notSignedIn
    case noServer
    case badResponse(Int)
    case noConnection

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "Not signed in to Plex."
        case .noServer: return "No Plex server selected."
        case .badResponse(let code): return "Plex returned an error (\(code))."
        case .noConnection: return "Couldn't reach the Plex server on any address."
        }
    }
}

/// Talks to plex.tv and to your Plex Media Server.
final class PlexClient {
    static let product = "Ice"

    let clientIdentifier: String
    var token: String?
    var server: SavedServer?
    /// Called when we fail over to a different server address, so it can be saved.
    var onServerURLChanged: ((SavedServer) -> Void)?

    // Requests to Plex (lists, details, progress). Rebuilt with brand-new connections whenever the phone's network
    // changes or a request times out: an old pooled connection can be dead inside the VPN tunnel and just hang,
    // so nothing would play until the VPN was switched off and on.
    private static func makeSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.waitsForConnectivity = false
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }
    private var _session = PlexClient.makeSession()
    private var sessionStale = false
    private let sessionLock = NSLock()
    private let netMonitor = NWPathMonitor()
    private var lastPath: String?

    private var session: URLSession {
        sessionLock.lock(); defer { sessionLock.unlock() }
        if sessionStale {
            let old = _session
            _session = Self.makeSession()
            sessionStale = false
            old.finishTasksAndInvalidate()
        }
        return _session
    }

    /// Next request opens new connections.
    func freshConnections() {
        sessionLock.lock(); sessionStale = true; sessionLock.unlock()
    }

    private func watchNetwork() {
        netMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let sig = "\(path.status)-" + path.availableInterfaces.map(\.name).joined(separator: ",")
            self.sessionLock.lock()
            let changed = self.lastPath != nil && self.lastPath != sig
            self.lastPath = sig
            if changed { self.sessionStale = true }
            self.sessionLock.unlock()
        }
        netMonitor.start(queue: DispatchQueue(label: "plex.net"))
    }

    init(clientIdentifier: String) {
        self.clientIdentifier = clientIdentifier
        watchNetwork()
    }

    // MARK: - Headers

    func plexHeaders(token: String? = nil) -> [String: String] {
        var h: [String: String] = [
            "Accept": "application/json",
            "X-Plex-Client-Identifier": clientIdentifier,
            "X-Plex-Product": Self.product,
            "X-Plex-Version": "1.0",
            "X-Plex-Platform": "iOS",
            "X-Plex-Device": "iPhone",
            "X-Plex-Device-Name": "Ice",
        ]
        if let t = token { h["X-Plex-Token"] = t }
        return h
    }

    private func request(_ url: URL, method: String = "GET", token: String?, timeout: TimeInterval? = nil) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        if let timeout { r.timeoutInterval = timeout }
        for (k, v) in plexHeaders(token: token) { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }

    private func send(_ req: URLRequest) async throws -> Data {
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.dataCompat(for: req)
        } catch {
            if let e = error as? URLError, [.timedOut, .networkConnectionLost, .cannotConnectToHost,
                                            .notConnectedToInternet].contains(e.code) {
                freshConnections()
            }
            throw error
        }
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw PlexError.badResponse(http.statusCode)
        }
        return data
    }

    // MARK: - plex.tv sign-in (PIN flow)

    func createPin() async throws -> PlexPin {
        let url = URL(string: "https://plex.tv/api/v2/pins?strong=true")!
        let data = try await send(request(url, method: "POST", token: nil))
        return try JSONDecoder().decode(PlexPin.self, from: data)
    }

    func checkPin(id: Int) async throws -> PlexPin {
        let url = URL(string: "https://plex.tv/api/v2/pins/\(id)")!
        let data = try await send(request(url, token: nil))
        return try JSONDecoder().decode(PlexPin.self, from: data)
    }

    func authURL(for pin: PlexPin) -> URL {
        // Plex's auth page reads its parameters from the URL fragment.
        let id = clientIdentifier.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? clientIdentifier
        let code = pin.code.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? pin.code
        let s = "https://app.plex.tv/auth#?clientID=\(id)&code=\(code)&context%5Bdevice%5D%5Bproduct%5D=\(Self.product)"
        return URL(string: s) ?? URL(string: "https://app.plex.tv")!
    }

    // MARK: - Servers

    func servers() async throws -> [PlexResource] {
        guard let token else { throw PlexError.notSignedIn }
        let url = URL(string: "https://clients.plex.tv/api/v2/resources?includeHttps=1&includeRelay=1")!
        let data = try await send(request(url, token: token))
        let all = try JSONDecoder().decode([PlexResource].self, from: data)
        return all.filter { $0.isServer }
    }

    /// Tries each address for a server (local first, relay last) and returns the first that answers.
    func connect(to resource: PlexResource) async throws -> SavedServer {
        let serverToken = resource.accessToken ?? token ?? ""
        let conns = (resource.connections ?? []).sorted { a, b in
            func rank(_ c: PlexConnection) -> Int {
                if c.relay == true { return 2 }
                return c.local == true ? 0 : 1
            }
            return rank(a) < rank(b)
        }
        let uris = conns.map(\.uri)
        guard let working = await firstReachable(uris: uris, token: serverToken) else {
            throw PlexError.noConnection
        }
        return SavedServer(name: resource.name, clientIdentifier: resource.clientIdentifier,
                           accessToken: serverToken, baseURL: working, allURIs: uris)
    }

    private func firstReachable(uris: [String], token: String) async -> String? {
        for uri in uris {
            guard let url = URL(string: uri + "/identity") else { continue }
            if (try? await send(request(url, token: token, timeout: 5))) != nil { return uri }
        }
        return nil
    }

    // MARK: - Server requests (with fail-over between addresses)

    private func serverGET(_ path: String, query: [URLQueryItem] = []) async throws -> Data {
        guard let server else { throw PlexError.noServer }
        do {
            return try await send(request(try serverURL(base: server.baseURL, path: path, query: query),
                                          token: server.accessToken))
        } catch let err as URLError {
            // Address stopped working (e.g. truck left the home Wi-Fi). Try the others.
            let others = server.allURIs.filter { $0 != server.baseURL }
            guard let working = await firstReachable(uris: others, token: server.accessToken) else { throw err }
            let updated = SavedServer(name: server.name, clientIdentifier: server.clientIdentifier,
                                      accessToken: server.accessToken, baseURL: working, allURIs: server.allURIs)
            self.server = updated
            onServerURLChanged?(updated)
            return try await send(request(try serverURL(base: working, path: path, query: query),
                                          token: updated.accessToken))
        }
    }

    private func serverURL(base: String, path: String, query: [URLQueryItem]) throws -> URL {
        guard var comps = URLComponents(string: base + path) else { throw PlexError.noServer }
        // includeGuids: IMDb IDs, for the IMDb ratings.
        comps.queryItems = (comps.queryItems ?? []) + query + [URLQueryItem(name: "includeGuids", value: "1")]
        guard let url = comps.url else { throw PlexError.noServer }
        return url
    }

    private func decodeItems(_ data: Data) throws -> [PlexItem] {
        try JSONDecoder().decode(PlexResponse<MetadataContainer>.self, from: data).MediaContainer.Metadata ?? []
    }

    private func decodeHubs(_ data: Data) throws -> [PlexHub] {
        try JSONDecoder().decode(PlexResponse<HubsContainer>.self, from: data).MediaContainer.Hub ?? []
    }

    // MARK: - Library

    func sections() async throws -> [PlexSection] {
        let data = try await serverGET("/library/sections")
        let dirs = try JSONDecoder().decode(PlexResponse<SectionsContainer>.self, from: data).MediaContainer.Directory ?? []
        return dirs.filter { $0.isVideo }
    }

    /// Continue Watching = On Deck (in-progress videos and the next episode of shows you're watching,
    /// newest first) plus anything extra the server's Continue Watching hub has. The hub on its own leaves
    /// out a next episode that hasn't been started (e.g. S3E2 after finishing S3E1).
    func continueWatching() async throws -> [PlexItem] {
        var hub: [PlexItem] = []
        if let data = try? await serverGET("/hubs/home/continueWatching"),
           let hubs = try? decodeHubs(data) {
            hub = hubs.flatMap { $0.Metadata ?? [] }
        }
        if hub.isEmpty,
           let data = try? await serverGET("/hubs", query: [URLQueryItem(name: "count", value: "30")]),
           let hubs = try? decodeHubs(data) {
            let match = hubs.first { ($0.hubIdentifier ?? "").contains("continue") }
                ?? hubs.first { ($0.hubIdentifier ?? "").contains("ondeck") }
            hub = match?.Metadata ?? []
        }
        let deck = (try? decodeItems(try await serverGET("/library/onDeck"))) ?? []
        if deck.isEmpty && hub.isEmpty { return try decodeItems(try await serverGET("/library/onDeck")) }

        var out: [PlexItem] = []
        var seen = Set<String>()
        var shows = Set<String>()
        for item in deck + hub {
            guard seen.insert(item.ratingKey.value).inserted else { continue }
            if item.type == "episode", let show = item.grandparentRatingKey?.value {
                guard shows.insert(show).inserted else { continue }   // one entry per show
            }
            out.append(item)
        }
        return out
    }

    func recentlyAdded(section: String, count: Int = 30) async throws -> [PlexItem] {
        let data = try await serverGET("/library/sections/\(section)/recentlyAdded", query: [
            URLQueryItem(name: "X-Plex-Container-Start", value: "0"),
            URLQueryItem(name: "X-Plex-Container-Size", value: String(count)),
        ])
        return try decodeItems(data)
    }

    func items(section: String, sort: String, unwatchedOnly: Bool, start: Int, size: Int) async throws -> (items: [PlexItem], total: Int?) {
        var q = [
            URLQueryItem(name: "sort", value: sort),
            URLQueryItem(name: "X-Plex-Container-Start", value: String(start)),
            URLQueryItem(name: "X-Plex-Container-Size", value: String(size)),
        ]
        if unwatchedOnly { q.append(URLQueryItem(name: "unwatched", value: "1")) }
        let data: Data
        do {
            data = try await serverGET("/library/sections/\(section)/all", query: q)
        } catch PlexError.badResponse(let code) where sort.hasPrefix("episode.") {
            // Older servers without "newest episode" sorting: fall back to when the show was added.
            _ = code
            q[0] = URLQueryItem(name: "sort", value: "addedAt:desc")
            data = try await serverGET("/library/sections/\(section)/all", query: q)
        }
        let mc = try JSONDecoder().decode(PlexResponse<MetadataContainer>.self, from: data).MediaContainer
        return (mc.Metadata ?? [], mc.totalSize)
    }

    func children(of ratingKey: String) async throws -> [PlexItem] {
        try decodeItems(try await serverGET("/library/metadata/\(ratingKey)/children"))
    }

    /// Fresh copy of one item (to get the latest resume position). checkFiles: Plex also says, per version,
    /// whether its file is still there (exists=false when not).
    func metadata(_ ratingKey: String, checkFiles: Bool = false) async throws -> PlexItem? {
        if ratingKey.hasPrefix("live:") { return nil }       // Live TV channel: nothing on Plex
        let q = checkFiles ? [URLQueryItem(name: "checkFiles", value: "1")] : []
        return try decodeItems(try await serverGET("/library/metadata/\(ratingKey)", query: q)).first
    }

    // MARK: - Which version to play

    struct VersionCheck {
        var ok = false
        var codes: [Int: String] = [:]
        var dead: [Int] = []
        var refused: [Int] = []
        var unreachable = false
    }

    /// Plex won't send any version: what's wrong, in plain words.
    struct VersionProblem {
        enum Kind { case dead, missing, refused, other }
        let kind: Kind
        let message: String
        let deadIDs: [Int]
    }

    /// Asks Plex for the first 1 KB of a file, as the player would. 206/200 = Plex sends it; 503 = Plex refuses
    /// it (it would play a different version); 404 = the file is gone. Throws if the server can't be reached.
    func probePart(_ key: String) async throws -> Int {
        guard let server, let url = URL(string: server.baseURL + key) else { throw PlexError.noServer }
        var r = request(url, token: server.accessToken, timeout: 10)
        r.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        let (_, resp) = try await session.dataCompat(for: r)
        return (resp as? HTTPURLResponse)?.statusCode ?? 0
    }

    /// Picks the version Plex will actually send: versions whose file is gone are skipped, the rest are tried
    /// with a 1 KB request, and the first one Plex sends is chosen (item.firstPart then points at it).
    func chooseVersion(_ item: PlexItem) async -> (PlexItem, VersionCheck) {
        var item = item
        var c = VersionCheck()
        let media = item.Media ?? []
        guard !media.isEmpty else { return (item, c) }
        var alive: [Int] = []
        for (i, m) in media.enumerated() {
            if m.Part?.first?.exists == false { c.dead.append(i); c.codes[i] = "missing" } else { alive.append(i) }
        }
        for i in alive {
            guard let key = media[i].Part?.first?.key else { continue }
            do {
                let code = try await probePart(key)
                c.codes[i] = String(code)
                if code == 200 || code == 206 { item.chosenMedia = i; c.ok = true; break }
                if code == 503 { c.refused.append(i) }
            } catch {
                c.codes[i] = (error as? URLError).map { "error \($0.code.rawValue)" } ?? "error"
                c.unreachable = true
                break
            }
        }
        if !c.ok, !c.unreachable, let first = alive.first { item.chosenMedia = first }
        let line = media.indices.map { i -> String in
            let f = (media[i].Part?.first?.file ?? "").components(separatedBy: "/").last ?? ""
            return "\(i): \(f) -> \(c.codes[i] ?? "not tried")"
        }.joined(separator: "; ")
        IceLog.info("Versions of \(item.displayTitle): \(line)")
        return (item, c)
    }

    static func versionProblem(_ item: PlexItem, _ c: VersionCheck) -> VersionProblem? {
        let media = item.Media ?? []
        if c.ok || c.unreachable || media.isEmpty { return nil }
        func name(_ i: Int) -> String { (media[i].Part?.first?.file ?? "").components(separatedBy: "/").last ?? "" }
        let alive = media.indices.filter { !c.dead.contains($0) }
        if !c.dead.isEmpty && !c.refused.isEmpty {
            return VersionProblem(kind: .dead,
                message: "Plex is holding on to a copy of this video whose file was deleted (\(c.dead.map(name).joined(separator: ", "))), so it won't send the good copy. Remove the deleted copy from Plex to play it.",
                deadIDs: c.dead.compactMap { media[$0].id })
        }
        if alive.isEmpty || alive.allSatisfy({ c.codes[$0] == "404" }) {
            return VersionProblem(kind: .missing,
                message: "This video's file is missing on the server. (If every video says this, the server's storage is down.)",
                deadIDs: [])
        }
        if !c.refused.isEmpty {
            return VersionProblem(kind: .refused, message: "Plex refused to send this video (503).", deadIDs: [])
        }
        let code = alive.compactMap { c.codes[$0] }.first ?? "?"
        return VersionProblem(kind: .other, message: "Plex answered \(code) for this video instead of sending it.", deadIDs: [])
    }

    /// Removes one version from Plex (Plex's own "Delete" for a version). Only used for a version whose file is
    /// already gone, so nothing on disk is touched.
    func deleteVersion(itemKey: String, mediaID: Int) async throws {
        try await serverSend("DELETE", "/library/metadata/\(itemKey)/media/\(mediaID)")
    }

    func refreshItem(_ key: String) async {
        try? await serverSend("PUT", "/library/metadata/\(key)/refresh")
    }

    private func serverSend(_ method: String, _ path: String) async throws {
        guard let server, let url = URL(string: server.baseURL + path) else { throw PlexError.noServer }
        _ = try await send(request(url, method: method, token: server.accessToken, timeout: 15))
    }

    /// Next unwatched (or in-progress) episode of a show, for a "Play" button on a show.
    func allEpisodes(showKey: String) async throws -> [PlexItem] {
        try decodeItems(try await serverGET("/library/metadata/\(showKey)/allLeaves"))
    }

    func nextEpisode(showKey: String) async throws -> PlexItem? {
        let eps = try decodeItems(try await serverGET("/library/metadata/\(showKey)/allLeaves"))
        return eps.first { ($0.viewOffset ?? 0) > 0 } ?? eps.first { ($0.viewCount ?? 0) == 0 } ?? eps.first
    }

    /// Full details including intro/credits markers and subtitle files.
    func details(_ ratingKey: String) async throws -> PlexItem? {
        if ratingKey.hasPrefix("live:") { return nil }
        return try decodeItems(try await serverGET("/library/metadata/\(ratingKey)",
                                            query: [URLQueryItem(name: "includeMarkers", value: "1")])).first
    }

    /// The episode right after / before this one, across seasons.
    func episode(adjacentTo item: PlexItem, offset: Int) async throws -> PlexItem? {
        guard item.type == "episode", let show = item.grandparentRatingKey?.value else { return nil }
        let eps = try decodeItems(try await serverGET("/library/metadata/\(show)/allLeaves"))
        guard let i = eps.firstIndex(where: { $0.ratingKey == item.ratingKey }) else { return nil }
        let j = i + offset
        return eps.indices.contains(j) ? eps[j] : nil
    }

    // MARK: - Online subtitles (the same search Plex's own apps use)

    /// Subtitles the server finds online for this video, best first.
    func searchSubtitles(_ ratingKey: String, language: String, hearingImpaired: Bool) async throws -> [OnlineSubtitle] {
        let data = try await serverGET("/library/metadata/\(ratingKey)/subtitles", query: [
            URLQueryItem(name: "language", value: language),
            URLQueryItem(name: "hearingImpaired", value: hearingImpaired ? "1" : "0"),
            URLQueryItem(name: "forced", value: "0"),
        ])
        let list = (try JSONDecoder().decode(PlexResponse<OnlineSubtitleContainer>.self, from: data)).MediaContainer.Stream ?? []
        return list.filter { $0.key != nil }.sorted {
            $0.isPerfect != $1.isPerfect ? $0.isPerfect : $0.scoreValue > $1.scoreValue
        }
    }

    /// Tells the server to fetch that subtitle and keep it with the video (it shows up a moment later).
    func downloadSubtitle(_ ratingKey: String, streamKey: String) async throws {
        guard let server else { throw PlexError.noServer }
        let url = try serverURL(base: server.baseURL, path: "/library/metadata/\(ratingKey)/subtitles",
                                query: [URLQueryItem(name: "key", value: streamKey)])
        _ = try await send(request(url, method: "PUT", token: server.accessToken, timeout: 40))
    }

    /// Address of a subtitle file Plex keeps next to a video.
    func streamURL(_ key: String) -> URL? {
        guard let server else { return nil }
        var comps = URLComponents(string: server.baseURL + key)
        comps?.queryItems = [URLQueryItem(name: "X-Plex-Token", value: server.accessToken)]
        return comps?.url
    }

    /// Downloads a subtitle file into Caches/subtitles and returns where it is (nil if it can't be had).
    /// Plex's first answer for a subtitle it just downloaded can come back broken (it sends Content-Length
    /// twice and nginx turns that into a 502), so a failed try waits and asks again.
    func localSubtitle(_ key: String, tries: Int = 4) async -> URL? {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("subtitles", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var last = ""
        for n in 1...tries {
            do {
                let data = try await serverGET(key)
                if !data.isEmpty {
                    let head = String(decoding: data.prefix(400), as: UTF8.self).lowercased()
                    let ext = head.contains("[script info]") ? "ass"
                        : head.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("webvtt") ? "vtt"
                        : head.contains("<sami") ? "smi" : "srt"
                    let name = key.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        .replacingOccurrences(of: "/", with: "_")
                    let file = folder.appendingPathComponent("\(name).\(ext)")
                    try data.write(to: file, options: .atomic)
                    if n > 1 { IceLog.info("Subtitle \(key): got it on try \(n) (\(last))") }
                    return file
                }
                last = "empty answer"
            } catch {
                last = "\(error)"
            }
            IceLog.info("Subtitle \(key): try \(n) failed (\(last))")
            if n < tries { try? await Task.sleep(nanoseconds: UInt64(1_500_000_000 * Double(n))) }
        }
        return nil
    }

    func search(_ text: String) async throws -> [PlexItem] {
        let data = try await serverGET("/hubs/search", query: [
            URLQueryItem(name: "query", value: text),
            URLQueryItem(name: "limit", value: "20"),
        ])
        let hubs = try decodeHubs(data)
        return hubs
            .filter { ["movie", "show", "episode"].contains($0.type ?? "") }
            .flatMap { $0.Metadata ?? [] }
    }

    // MARK: - Watch state

    func reportTimeline(item: PlexItem, state: String, timeMs: Int, durationMs: Int) async {
        if item.ratingKey.value.hasPrefix("live:") { return }  // Live TV: nothing to tell Plex
        _ = try? await serverGET("/:/timeline", query: [
            URLQueryItem(name: "ratingKey", value: item.ratingKey.value),
            URLQueryItem(name: "key", value: "/library/metadata/\(item.ratingKey.value)"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "time", value: String(timeMs)),
            URLQueryItem(name: "duration", value: String(durationMs)),
        ])
    }

    func markWatched(_ ratingKey: String) async {
        if ratingKey.hasPrefix("live:") { return }
        _ = try? await serverGET("/:/scrobble", query: [
            URLQueryItem(name: "identifier", value: "com.plexapp.plugins.library"),
            URLQueryItem(name: "key", value: ratingKey),
        ])
    }

    func markUnwatched(_ ratingKey: String) async {
        _ = try? await serverGET("/:/unscrobble", query: [
            URLQueryItem(name: "identifier", value: "com.plexapp.plugins.library"),
            URLQueryItem(name: "key", value: ratingKey),
        ])
    }

    func stopTranscode(session: String) async {
        _ = try? await serverGET("/video/:/transcode/universal/stop", query: [
            URLQueryItem(name: "session", value: session),
        ])
    }

    // MARK: - URLs for images and video

    func imageURL(_ path: String?, width: Int = 300, height: Int = 450) -> URL? {
        guard let path, let server else { return nil }
        var comps = URLComponents(string: server.baseURL + "/photo/:/transcode")
        comps?.queryItems = [
            URLQueryItem(name: "width", value: String(width)),
            URLQueryItem(name: "height", value: String(height)),
            URLQueryItem(name: "minSize", value: "1"),
            URLQueryItem(name: "upscale", value: "1"),
            URLQueryItem(name: "url", value: path),
            URLQueryItem(name: "X-Plex-Token", value: server.accessToken),
        ]
        return comps?.url
    }

    /// Direct-play address of the original file (no server-side conversion at all).
    /// For AirPlay: Plex repackages the video as a stream Apple TV can play (copying the picture and sound as they
    /// are when it can, converting only what it must). Subtitles follow what's picked in Plex (off unless chosen).
    func castURL(for item: PlexItem, session: String) -> URL? {
        guard let server else { return nil }
        var comps = URLComponents(string: server.baseURL + "/video/:/transcode/universal/start.m3u8")
        comps?.queryItems = [
            URLQueryItem(name: "path", value: "/library/metadata/\(item.ratingKey.value)"),
            URLQueryItem(name: "mediaIndex", value: "0"),
            URLQueryItem(name: "partIndex", value: "0"),
            URLQueryItem(name: "protocol", value: "hls"),
            URLQueryItem(name: "fastSeek", value: "1"),
            URLQueryItem(name: "directPlay", value: "0"),
            URLQueryItem(name: "directStream", value: "1"),
            URLQueryItem(name: "directStreamAudio", value: "1"),
            URLQueryItem(name: "videoQuality", value: "100"),
            URLQueryItem(name: "maxVideoBitrate", value: "200000"),
            URLQueryItem(name: "videoResolution", value: "3840x2160"),
            URLQueryItem(name: "session", value: session),
            URLQueryItem(name: "X-Plex-Session-Identifier", value: session),
            URLQueryItem(name: "X-Plex-Client-Identifier", value: clientIdentifier),
            URLQueryItem(name: "X-Plex-Product", value: Self.product),
            URLQueryItem(name: "X-Plex-Platform", value: "iOS"),
            URLQueryItem(name: "X-Plex-Device", value: "iPhone"),
            URLQueryItem(name: "X-Plex-Token", value: server.accessToken),
        ]
        return comps?.url
    }

    /// For CarTV and other DLNA screens that can't play the original file: the same stream the web version uses —
    /// the picture copied untouched, only the sound converted (to AAC), no subtitles, starting `offset` seconds in.
    func compatibleStreamURL(for item: PlexItem, session: String, offset: Double) -> URL? {
        guard let server else { return nil }
        var comps = URLComponents(string: server.baseURL + "/video/:/transcode/universal/start.m3u8")
        comps?.queryItems = [
            URLQueryItem(name: "path", value: "/library/metadata/\(item.ratingKey.value)"),
            URLQueryItem(name: "mediaIndex", value: "0"),
            URLQueryItem(name: "partIndex", value: "0"),
            URLQueryItem(name: "protocol", value: "hls"),
            URLQueryItem(name: "offset", value: String(Int(max(offset, 0)))),
            URLQueryItem(name: "fastSeek", value: "1"),
            URLQueryItem(name: "directPlay", value: "0"),
            URLQueryItem(name: "directStream", value: "1"),
            URLQueryItem(name: "directStreamAudio", value: "0"),
            URLQueryItem(name: "subtitles", value: "none"),
            URLQueryItem(name: "videoQuality", value: "100"),
            URLQueryItem(name: "maxVideoBitrate", value: "200000"),
            URLQueryItem(name: "videoResolution", value: "3840x2160"),
            URLQueryItem(name: "location", value: "lan"),
            URLQueryItem(name: "session", value: session),
            URLQueryItem(name: "X-Plex-Session-Identifier", value: session),
            URLQueryItem(name: "X-Plex-Client-Identifier", value: clientIdentifier),
            URLQueryItem(name: "X-Plex-Product", value: Self.product),
            URLQueryItem(name: "X-Plex-Platform", value: "iOS"),
            URLQueryItem(name: "X-Plex-Device", value: "CarTV"),
            URLQueryItem(name: "X-Plex-Token", value: server.accessToken),
        ]
        return comps?.url
    }

    func stopCast(session: String) async {
        _ = try? await serverGET("/video/:/transcode/universal/stop", query: [URLQueryItem(name: "session", value: session)])
    }

    /// Before AirPlay: if Plex has a non-English audio track picked for this video, pick the English one
    /// (AirPlay plays whatever Plex has picked).
    func preferEnglishAudio(_ item: PlexItem) async {
        guard let server else { return }
        var part = item.firstPart
        if part?.Stream == nil, let full = try? await details(item.ratingKey.value) { part = full.firstPart }
        guard let part, let partID = part.id else { return }
        let audio = (part.Stream ?? []).filter { $0.streamType == 2 }
        guard audio.count > 1 else { return }
        let isEnglish: (PlexStream) -> Bool = { s in
            ["eng", "en"].contains((s.languageCode ?? "").lowercased()) || (s.language ?? "").lowercased() == "english"
        }
        let picked = audio.first { $0.isSelected } ?? audio.first
        if let picked, isEnglish(picked) { return }
        guard let eng = audio.first(where: isEnglish), let sid = eng.id,
              var comps = URLComponents(string: server.baseURL + "/library/parts/\(partID)") else { return }
        comps.queryItems = [URLQueryItem(name: "audioStreamID", value: String(sid)), URLQueryItem(name: "allParts", value: "1")]
        guard let url = comps.url else { return }
        _ = try? await send(request(url, method: "PUT", token: server.accessToken))
    }

    func directURL(partKey: String) -> URL? {
        guard let server else { return nil }
        var comps = URLComponents(string: server.baseURL + partKey)
        comps?.queryItems = [
            URLQueryItem(name: "X-Plex-Token", value: server.accessToken),
            URLQueryItem(name: "X-Plex-Client-Identifier", value: clientIdentifier),
            URLQueryItem(name: "X-Plex-Product", value: Self.product),
        ]
        return comps?.url
    }

    func directURL(for item: PlexItem) -> URL? {
        guard let server, let partKey = item.firstPart?.key else { return nil }
        var comps = URLComponents(string: server.baseURL + partKey)
        comps?.queryItems = [
            URLQueryItem(name: "X-Plex-Token", value: server.accessToken),
            URLQueryItem(name: "X-Plex-Client-Identifier", value: clientIdentifier),
            URLQueryItem(name: "X-Plex-Product", value: Self.product),
        ]
        return comps?.url
    }
}
