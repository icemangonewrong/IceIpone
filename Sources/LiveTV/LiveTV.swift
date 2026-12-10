import Foundation
import SwiftUI

// Live TV from an IPTV provider (Xtream Codes login): channels, groups, favorites and the TV guide.
// The channel list is kept on the phone so Live TV opens at once, and refreshed from the provider in the
// background (every 6 hours, or when asked). Guide data is fetched per channel, only for channels on screen.
// The password is never written to the log (stream links contain it).

struct LivePlaylist: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var server: String
    var user: String
    var pass: String
}

struct LiveChannel: Codable, Identifiable, Hashable {
    let id: String
    let num: Int
    let name: String
    let logo: String?
    let group: String

    var logoURL: URL? { logo.flatMap { $0.isEmpty ? nil : URL(string: $0) } }
}

struct LiveGroup: Codable, Identifiable, Hashable {
    let id: String
    let name: String
}

struct LiveProgram: Identifiable, Hashable {
    let title: String
    let desc: String
    let start: Date
    let end: Date
    var id: String { "\(start.timeIntervalSince1970)-\(title)" }

    func progress(_ now: Date = Date()) -> Double {
        let len = end.timeIntervalSince(start)
        guard len > 0 else { return 0 }
        return min(1, max(0, now.timeIntervalSince(start) / len))
    }
    func left(_ now: Date = Date()) -> TimeInterval { max(0, end.timeIntervalSince(now)) }
}

enum XtreamError: LocalizedError {
    case unreachable, refused, http(Int), unreadable
    var errorDescription: String? {
        switch self {
        case .unreachable: return "Couldn't reach the provider."
        case .refused: return "The provider turned down the username or password."
        case .http(let c): return "The provider answered HTTP \(c)."
        case .unreadable: return "The provider's answer wasn't readable (is the server address right?)."
        }
    }
}

/// The provider's Xtream Codes API.
final class XtreamClient {
    let server: String
    let user: String
    let pass: String
    var formats: [String] = []
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral     // fresh connections: pooled ones go dead after a network change
        c.timeoutIntervalForRequest = 25
        c.httpAdditionalHeaders = ["User-Agent": "Ice/1.0 (iPhone) IPTV"]
        return URLSession(configuration: c)
    }()

    init(server: String, user: String, pass: String) {
        self.server = Self.normalize(server)
        self.user = user.trimmingCharacters(in: .whitespaces)
        self.pass = pass.trimmingCharacters(in: .whitespaces)
    }

    static func normalize(_ s: String) -> String {
        var s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return s }
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") { s = "http://" + s }
        for tail in ["/player_api.php", "/get.php", "/xmltv.php"] {
            if let r = s.range(of: tail, options: .caseInsensitive) { s = String(s[..<r.lowerBound]) }
        }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private func get(_ params: [String: String], timeout: TimeInterval = 25) async throws -> Any {
        guard var comps = URLComponents(string: server + "/player_api.php") else { throw XtreamError.unreadable }
        var items = [URLQueryItem(name: "username", value: user), URLQueryItem(name: "password", value: pass)]
        for (k, v) in params { items.append(URLQueryItem(name: k, value: v)) }
        comps.queryItems = items
        // "+" in a password would be read as a space by the server
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = comps.url else { throw XtreamError.unreadable }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        let data: Data
        let resp: URLResponse
        do { (data, resp) = try await session.dataCompat(for: req) } catch {
            if isCancellation(error) { throw error }
            throw XtreamError.unreachable
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw XtreamError.refused }
        if code != 200 { throw XtreamError.http(code) }
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { throw XtreamError.unreadable }
        return obj
    }

    @discardableResult
    func login() async throws -> [String: Any] {
        let d = try await get([:], timeout: 20) as? [String: Any]
        guard let ui = d?["user_info"] as? [String: Any], "\(ui["auth"] ?? "0")" == "1" else { throw XtreamError.refused }
        formats = (ui["allowed_output_formats"] as? [Any])?.map { "\($0)" } ?? []
        return d ?? [:]
    }

    func groups() async throws -> [LiveGroup] {
        let arr = try await get(["action": "get_live_categories"]) as? [[String: Any]] ?? []
        return arr.map { LiveGroup(id: "\($0["category_id"] ?? "")", name: (($0["category_name"] as? String) ?? "Other").trimmingCharacters(in: .whitespaces)) }
    }

    func channels() async throws -> [LiveChannel] {
        let arr = try await get(["action": "get_live_streams"], timeout: 90) as? [[String: Any]] ?? []
        return arr.compactMap { d in
            let type = "\(d["stream_type"] ?? "live")"
            guard ["live", "created_live", "radio_streams"].contains(type) else { return nil }
            let id = "\(d["stream_id"] ?? "")"
            guard !id.isEmpty else { return nil }
            let num = Int("\(d["num"] ?? "0")") ?? 0
            let name = ((d["name"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            return LiveChannel(id: id, num: num, name: name.isEmpty ? "Channel \(id)" : name,
                               logo: (d["stream_icon"] as? String)?.trimmingCharacters(in: .whitespaces),
                               group: "\(d["category_id"] ?? "")")
        }
    }

    func shortEPG(_ id: String, limit: Int = 12) async throws -> [LiveProgram] {
        let d = try await get(["action": "get_short_epg", "stream_id": id, "limit": "\(limit)"], timeout: 15) as? [String: Any]
        let rows = d?["epg_listings"] as? [[String: Any]] ?? []
        func b64(_ v: Any?) -> String {
            guard let s = v as? String, !s.isEmpty else { return "" }
            if let data = Data(base64Encoded: s), let t = String(data: data, encoding: .utf8) { return t.trimmingCharacters(in: .whitespacesAndNewlines) }
            return s
        }
        return rows.compactMap { e in
            guard let st = Double("\(e["start_timestamp"] ?? "")"),
                  let en = Double("\(e["stop_timestamp"] ?? e["end_timestamp"] ?? "")") else { return nil }
            let t = b64(e["title"])
            return LiveProgram(title: t.isEmpty ? "No information" : t, desc: b64(e["description"]),
                               start: Date(timeIntervalSince1970: st), end: Date(timeIntervalSince1970: en))
        }.sorted { $0.start < $1.start }
    }

    func streamURL(_ ch: LiveChannel) -> URL? {
        // VLC plays the plain transport stream best; HLS if that's all the account allows.
        let fmt = (formats.isEmpty || formats.contains("ts")) ? "ts" : (formats.contains("m3u8") ? "m3u8" : formats[0])
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let u = user.addingPercentEncoding(withAllowedCharacters: allowed) ?? user
        let p = pass.addingPercentEncoding(withAllowedCharacters: allowed) ?? pass
        return URL(string: "\(server)/live/\(u)/\(p)/\(ch.id).\(fmt)")
    }
}

@MainActor
final class LiveTV: ObservableObject {
    static let shared = LiveTV()
    static let favoritesID = "__fav__", allID = "__all__", recentID = "__recent__"

    @Published private(set) var playlists: [LivePlaylist] = []
    @Published private(set) var activeID: String = ""
    @Published private(set) var groups: [LiveGroup] = []
    @Published private(set) var channels: [LiveChannel] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    /// Bumped when guide data arrives, so lists redraw.
    @Published private(set) var guideVersion = 0
    @Published private(set) var listVersion = 0

    private(set) var byID: [String: LiveChannel] = [:]
    private(set) var groupCounts: [String: Int] = [:]
    private var client: XtreamClient?
    private var fetchedAt: Date = .distantPast
    private var guide: [String: (at: Date, progs: [LiveProgram])] = [:]
    private var asked: [String: Date] = [:]
    private var inFlight = 0
    private var waiting: [String] = []
    private var bumpPending = false
    private let defaults = UserDefaults.standard

    private init() {
        if let d = defaults.data(forKey: "iptvPlaylists"), let p = try? JSONDecoder().decode([LivePlaylist].self, from: d) {
            playlists = p
        }
        activeID = defaults.string(forKey: "iptvActive") ?? ""
        makeClient()
        readDisk()
    }

    var active: LivePlaylist? { playlists.first { $0.id == activeID } ?? playlists.first }
    var configured: Bool { client != nil }

    private func makeClient() {
        if let p = active { client = XtreamClient(server: p.server, user: p.user, pass: p.pass) } else { client = nil }
    }

    private func savePlaylists() {
        if let d = try? JSONEncoder().encode(playlists) { defaults.set(d, forKey: "iptvPlaylists") }
        defaults.set(activeID, forKey: "iptvActive")
    }

    // MARK: Playlists

    /// Checks the login, then saves the playlist, makes it the active one and loads its channels.
    func savePlaylist(name: String, server: String, user: String, pass: String, id: String? = nil) async throws {
        let c = XtreamClient(server: server, user: user, pass: pass)
        try await c.login()
        let pid = id ?? "p\(Int(Date().timeIntervalSince1970 * 1000))"
        let host = URL(string: c.server)?.host ?? "Playlist"
        let entry = LivePlaylist(id: pid, name: name.trimmingCharacters(in: .whitespaces).isEmpty ? host : name,
                                 server: c.server, user: c.user, pass: c.pass)
        playlists = playlists.filter { $0.id != pid } + [entry]
        activeID = pid
        savePlaylists()
        client = c
        guide = [:]
        IceLog.info("Live TV: signed in to playlist '\(entry.name)' (\(host))")
        try await fetchAll(c)
    }

    func use(_ id: String) {
        activeID = id
        savePlaylists()
        makeClient()
        groups = []; channels = []; byID = [:]; groupCounts = [:]; guide = [:]
        fetchedAt = .distantPast
        readDisk()
        listVersion += 1
        refresh()
    }

    func remove(_ id: String) {
        playlists.removeAll { $0.id == id }
        for key in ["iptvFavorites", "iptvPinned", "iptvRecent", "iptvLast", "iptvGroup"] {
            defaults.removeObject(forKey: "\(key).\(id)")
        }
        try? FileManager.default.removeItem(at: Self.cacheFile(id))
        if activeID == id || playlists.isEmpty { use(playlists.first?.id ?? "") } else { savePlaylists() }
    }

    func channelCount(_ id: String) -> Int? {
        if id == active?.id { return channels.isEmpty ? nil : channels.count }
        guard let d = try? Data(contentsOf: Self.cacheFile(id)),
              let saved = try? JSONDecoder().decode(Saved.self, from: d) else { return nil }
        return saved.channels.count
    }

    // MARK: Channel list

    private struct Saved: Codable {
        let server: String
        let user: String
        let at: Date
        let formats: [String]
        let groups: [LiveGroup]
        let channels: [LiveChannel]
    }

    private static func cacheFile(_ id: String) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("livetv-\(id).json")
    }

    private func readDisk() {
        guard let c = client, let p = active, let d = try? Data(contentsOf: Self.cacheFile(p.id)),
              let saved = try? JSONDecoder().decode(Saved.self, from: d),
              saved.server == c.server, saved.user == c.user else { return }
        set(saved.groups, saved.channels)
        fetchedAt = saved.at
        c.formats = saved.formats
    }

    private func set(_ g: [LiveGroup], _ ch: [LiveChannel]) {
        groups = g
        channels = ch
        byID = Dictionary(ch.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var counts: [String: Int] = [:]
        for c in ch { counts[c.group, default: 0] += 1 }
        groupCounts = counts
        listVersion += 1
    }

    /// Loads the channel list from the provider if it's more than 6 hours old (or `force`).
    func refresh(force: Bool = false) {
        guard let c = client, !loading else { return }
        if !force && !channels.isEmpty && Date().timeIntervalSince(fetchedAt) < 6 * 3600 { return }
        loading = true
        Task {
            do {
                if c.formats.isEmpty { try await c.login() }
                try await fetchAll(c)
                error = nil
            } catch {
                if !isCancellation(error) {
                    self.error = error.localizedDescription
                    IceLog.info("Live TV: \(error.localizedDescription)")
                }
            }
            loading = false
        }
    }

    private func fetchAll(_ c: XtreamClient) async throws {
        async let g = c.groups()
        async let ch = c.channels()
        let (groups, chans) = try await (g, ch)
        guard client === c, let p = active else { return }
        set(groups, chans)
        fetchedAt = Date()
        IceLog.info("Live TV: \(chans.count) channels in \(groups.count) groups")
        let saved = Saved(server: c.server, user: c.user, at: fetchedAt, formats: c.formats, groups: groups, channels: chans)
        let file = Self.cacheFile(p.id)
        DispatchQueue.global(qos: .utility).async {
            if let d = try? JSONEncoder().encode(saved) { try? d.write(to: file, options: .atomic) }
        }
    }

    func groupName(_ id: String) -> String {
        switch id {
        case Self.favoritesID: return "Favorites"
        case Self.allID: return "All channels"
        case Self.recentID: return "Recently watched"
        default: return groups.first { $0.id == id }?.name ?? "Channels"
        }
    }

    func count(_ id: String) -> Int {
        switch id {
        case Self.favoritesID: return favorites.count
        case Self.allID: return channels.count
        case Self.recentID: return recent.count
        default: return groupCounts[id] ?? 0
        }
    }

    /// Favorites, Recently watched, All, then pinned groups first, then the provider's order.
    var orderedGroups: [String] {
        let pins = pinned.filter { id in [Self.favoritesID, Self.allID, Self.recentID].contains(id) || groupCounts[id] != nil }
        let top = [Self.favoritesID, Self.recentID, Self.allID].filter { !pins.contains($0) }
        return pins + top + groups.map(\.id).filter { !pins.contains($0) }
    }

    func channelList(in group: String, sort: String, search: String) -> [LiveChannel] {
        var items: [LiveChannel]
        switch group {
        case Self.favoritesID: items = favorites.compactMap { byID[$0] }
        case Self.recentID: items = recent.compactMap { byID[$0] }
        case Self.allID: items = channels
        default: items = channels.filter { $0.group == group }
        }
        let t = search.trimmingCharacters(in: .whitespaces).lowercased()
        if !t.isEmpty {
            let pool = (group == Self.favoritesID || group == Self.recentID || t.count < 2) ? items : channels
            items = pool.filter { $0.name.lowercased().contains(t) }
        }
        if sort == "name" {
            items.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } else if group != Self.favoritesID && group != Self.recentID {
            items.sort { ($0.num == 0 ? Int.max : $0.num, $0.name) < ($1.num == 0 ? Int.max : $1.num, $1.name) }
        }
        return items
    }

    // MARK: Favorites, pinned groups, recent (per playlist)

    private func list(_ key: String) -> [String] { defaults.stringArray(forKey: "\(key).\(activeID)") ?? [] }
    private func put(_ key: String, _ v: [String]) {
        defaults.set(v, forKey: "\(key).\(activeID)")
        listVersion += 1
    }

    var favorites: [String] { list("iptvFavorites") }
    func isFavorite(_ id: String) -> Bool { favorites.contains(id) }
    func toggleFavorite(_ id: String) {
        var f = favorites
        if let i = f.firstIndex(of: id) { f.remove(at: i) } else { f.append(id) }
        put("iptvFavorites", f)
    }
    var pinned: [String] { list("iptvPinned") }
    func togglePin(_ id: String) {
        var p = pinned
        if let i = p.firstIndex(of: id) { p.remove(at: i) } else { p.insert(id, at: 0) }
        put("iptvPinned", p)
    }
    var recent: [String] { list("iptvRecent") }
    var lastGroup: String {
        get { defaults.string(forKey: "iptvGroup.\(activeID)") ?? Self.allID }
        set { defaults.set(newValue, forKey: "iptvGroup.\(activeID)") }
    }
    func watched(_ id: String) {
        var r = recent.filter { $0 != id }
        r.insert(id, at: 0)
        put("iptvRecent", Array(r.prefix(30)))
    }

    func streamURL(_ ch: LiveChannel) -> URL? { client?.streamURL(ch) }

    // MARK: Guide

    func guideFor(_ id: String) -> [LiveProgram] {
        let now = Date()
        return (guide[id]?.progs ?? []).filter { $0.end > now }
    }
    func hasGuide(_ id: String) -> Bool { guide[id] != nil }
    func nowNext(_ id: String) -> (LiveProgram?, LiveProgram?) {
        let g = guideFor(id)
        let now = Date()
        let cur = g.first { $0.start <= now && now < $0.end }
        let nxt = g.first { $0.start >= (cur?.end ?? now) }
        return (cur, nxt)
    }

    /// Fetch the guide for these channels (on screen) if missing or the current show has ended.
    func wantGuide(_ ids: [String], limit: Int = 12) {
        guard client != nil else { return }
        let now = Date()
        for id in ids {
            if let g = guide[id] {
                let fresh = now.timeIntervalSince(g.at) < 1800
                if fresh && (g.progs.isEmpty || g.progs.contains { $0.end > now.addingTimeInterval(60) }) { continue }
            }
            if let a = asked[id], now.timeIntervalSince(a) < 60 { continue }
            asked[id] = now
            waiting.append(id)
        }
        pump(limit: limit)
    }

    private func pump(limit: Int) {
        while inFlight < 4, !waiting.isEmpty, let c = client {
            let id = waiting.removeFirst()
            inFlight += 1
            Task {
                let progs = (try? await c.shortEPG(id, limit: limit)) ?? []
                inFlight -= 1
                if client === c {
                    guide[id] = (Date(), progs)
                    bumpGuide()
                }
                pump(limit: limit)
            }
        }
    }

    private func bumpGuide() {
        guard !bumpPending else { return }
        bumpPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.bumpPending = false
            self?.guideVersion += 1
        }
    }

}

/// Time formatting for Live TV ("23m", "1h 05m", "7:30 PM").
enum LiveFormat {
    static func timeLeft(_ secs: TimeInterval) -> String {
        let m = Int(secs / 60)
        return m >= 60 ? "\(m / 60)h \(String(format: "%02d", m % 60))m" : "\(max(m, 1))m"
    }

    static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f
    }()
}

extension PlexItem {
    /// A Live TV channel dressed as an item, so the player and CarPlay can show it (no Plex involved).
    static func live(_ ch: LiveChannel) -> PlexItem? {
        let d: [String: Any] = ["ratingKey": "live:\(ch.id)", "type": "live", "title": ch.name]
        guard let data = try? JSONSerialization.data(withJSONObject: d) else { return nil }
        return try? JSONDecoder().decode(PlexItem.self, from: data)
    }
    var isLive: Bool { type == "live" }
}
