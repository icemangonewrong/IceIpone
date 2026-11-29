import SwiftUI
import UIKit

// Ratings the way Seerr shows them: Rotten Tomatoes critics (tomato) and audience (popcorn), IMDb and TMDB.
// IMDb comes from IMDb's own ratings file (IMDbRatings). The rest come from the Plex item when the server has them,
// otherwise from Seerr, kept on the phone for a week. Settings pick which ones title pages show and which one goes
// on posters. Every badge opens that title's page; IMDb opens the IMDb app when it's installed.

enum RatingKind: String, CaseIterable {
    case rt, pop, imdb, tmdb

    var name: String {
        switch self {
        case .rt: return "Rotten Tomatoes (critics)"
        case .pop: return "Rotten Tomatoes (audience)"
        case .imdb: return "IMDb"
        case .tmdb: return "TMDB"
        }
    }

    func text(_ v: Double) -> String {
        switch self {
        case .rt: return "🍅 \(Int(v.rounded()))%"
        case .pop: return "🍿 \(Int(v.rounded()))%"
        case .imdb: return String(format: "IMDb %.1f", v)
        case .tmdb: return "TMDB \(Int((v * 10).rounded()))%"
        }
    }

    var colors: (bg: Color, fg: Color) {
        switch self {
        case .rt: return (Color(red: 0.23, green: 0.08, blue: 0.06), .white)
        case .pop: return (Color(red: 0.23, green: 0.16, blue: 0.06), .white)
        case .imdb: return (imdbYellow, .black)
        case .tmdb: return (Color(red: 0.05, green: 0.15, blue: 0.25), Color(red: 0.56, green: 0.81, blue: 0.63))
        }
    }
}

enum RatingSettings {
    static let shownKey = "ratingsShown"      // comma-separated kinds shown on title pages
    static let posterKey = "posterRating"     // the one on posters ("none" = no badge)

    static var shown: [RatingKind] {
        let raw = UserDefaults.standard.string(forKey: shownKey) ?? "rt,pop,imdb,tmdb"
        let set = Set(raw.split(separator: ",").map(String.init))
        return RatingKind.allCases.filter { set.contains($0.rawValue) }
    }

    static var poster: RatingKind? {
        let raw = UserDefaults.standard.string(forKey: posterKey) ?? "imdb"
        return RatingKind(rawValue: raw)
    }
}

/// Seerr's scores for one title.
struct SeerrScores: Codable {
    var t: Double
    var rt: Double?
    var pop: Double?
    var tmdb: Double?
    var imdb: Double?
    var imdbID: String?
    var rtURL: String?
}

/// Rotten Tomatoes + TMDB scores per title ("movie:603" / "tv:1399"), from Seerr, saved on the phone for a week.
@MainActor
final class RatingsStore: ObservableObject {
    static let shared = RatingsStore()
    @Published private(set) var version = 0
    private var data: [String: SeerrScores] = [:]
    private var busy = Set<String>()
    private var running = 0
    private var waiting: [() -> Void] = []
    private let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ratings.json")
    private var saveTask: Task<Void, Never>?

    init() {
        if let d = try? Data(contentsOf: file), let m = try? JSONDecoder().decode([String: SeerrScores].self, from: d) {
            data = m
        }
    }

    static func key(_ kind: String, _ id: Int) -> String { "\(kind):\(id)" }

    func get(_ kind: String?, _ id: Int?) -> SeerrScores? {
        guard let kind, let id, let e = data[Self.key(kind, id)] else { return nil }
        return Date().timeIntervalSince1970 - e.t < 7 * 86400 ? e : nil
    }

    /// Fetch in the background if missing (three at a time); views redraw when it's in.
    func want(_ kind: String?, _ id: Int?, client: SeerrClient?) {
        guard let kind, let id, kind == "movie" || kind == "tv", let client, get(kind, id) == nil else { return }
        let k = Self.key(kind, id)
        guard !busy.contains(k) else { return }
        busy.insert(k)
        let job = { [weak self] in
            guard let self else { return }
            self.running += 1
            Task { @MainActor in
                let e = await Self.fetch(client, kind, id)
                self.running -= 1
                self.busy.remove(k)
                if let e { self.data[k] = e; self.version += 1; self.scheduleSave() }
                if !self.waiting.isEmpty { self.waiting.removeFirst()() }
            }
        }
        if running < 3 { job() } else { waiting.append(job) }
    }

    /// Fetch now and wait (title pages).
    func load(_ kind: String, _ id: Int, client: SeerrClient) async {
        if get(kind, id) != nil { return }
        if let e = await Self.fetch(client, kind, id) {
            data[Self.key(kind, id)] = e
            version += 1
            scheduleSave()
        }
    }

    private static func fetch(_ c: SeerrClient, _ kind: String, _ id: Int) async -> SeerrScores? {
        guard let d = try? await c.call("GET", "/\(kind)/\(id)") as? [String: Any] else { return nil }
        var e = SeerrScores(t: Date().timeIntervalSince1970)
        e.tmdb = num(d["voteAverage"])
        e.imdbID = ((d["externalIds"] as? [String: Any])?["imdbId"] as? String) ?? (d["imdbId"] as? String)
        var rt: [String: Any] = [:]
        if kind == "movie" {
            let c2 = (try? await c.call("GET", "/movie/\(id)/ratingscombined")) as? [String: Any] ?? [:]
            rt = c2["rt"] as? [String: Any] ?? [:]
            e.imdb = num((c2["imdb"] as? [String: Any])?["criticsScore"])
        } else {
            rt = (try? await c.call("GET", "/tv/\(id)/ratings")) as? [String: Any] ?? [:]
        }
        e.rt = num(rt["criticsScore"])
        e.pop = num(rt["audienceScore"])
        e.rtURL = rt["url"] as? String
        if e.tmdb == 0 { e.tmdb = nil }
        return e
    }

    private static func num(_ v: Any?) -> Double? {
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let n = v as? NSNumber { return n.doubleValue }
        return nil
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled, let d = try? JSONEncoder().encode(self.data) else { return }
            try? d.write(to: self.file, options: .atomic)
        }
    }
}

/// Everything known about one title's scores, and where each badge goes.
struct RatingSource {
    var kind: String?          // Seerr kind: movie / tv (nil for episodes)
    var tmdbID: Int?
    var imdbID: String?
    var plex: [RatingKind: Double] = [:]
    var title: String = ""

    init(kind: String?, tmdbID: Int?, imdbID: String?, title: String = "", plex: [RatingKind: Double] = [:]) {
        self.kind = kind; self.tmdbID = tmdbID; self.imdbID = imdbID; self.title = title; self.plex = plex
    }

    /// A Plex movie or show (episodes: just their own IMDb score).
    init(_ item: PlexItem) {
        let t = item.type ?? ""
        kind = t == "movie" ? "movie" : (t == "show" ? "tv" : nil)
        tmdbID = kind == nil ? nil : item.tmdbID
        imdbID = item.imdbID
        title = item.title ?? ""
        var p: [RatingKind: Double] = [:]
        for r in item.Rating ?? [] {
            guard let v = r.value?.value else { continue }
            let img = r.image ?? ""
            if img.hasPrefix("rottentomatoes://") { p[r.type == "critic" ? .rt : .pop] = (v * 10).rounded() }
            else if img.hasPrefix("themoviedb://") { p[.tmdb] = v }
        }
        if (item.ratingImage ?? "").hasPrefix("rottentomatoes://"), let v = item.rating, p[.rt] == nil { p[.rt] = (v * 10).rounded() }
        if (item.audienceRatingImage ?? "").hasPrefix("rottentomatoes://"), let v = item.audienceRating, p[.pop] == nil { p[.pop] = (v * 10).rounded() }
        if (item.audienceRatingImage ?? "").hasPrefix("themoviedb://"), let v = item.audienceRating, p[.tmdb] == nil { p[.tmdb] = v }
        if let v = item.imdbRating { p[.imdb] = v }
        plex = p
    }

    @MainActor func scores() -> [RatingKind: Double] {
        var out = plex
        let e = RatingsStore.shared.get(kind, tmdbID)
        if out[.imdb] == nil, let v = IMDbRatings.shared.rating(imdbID ?? e?.imdbID) ?? e?.imdb { out[.imdb] = v }
        if out[.rt] == nil, let v = e?.rt { out[.rt] = v }
        if out[.pop] == nil, let v = e?.pop { out[.pop] = v }
        if out[.tmdb] == nil, let v = e?.tmdb { out[.tmdb] = v }
        return out
    }

    @MainActor func open(_ k: RatingKind) {
        let e = RatingsStore.shared.get(kind, tmdbID)
        let q = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        switch k {
        case .imdb:
            if let id = imdbID ?? e?.imdbID { openIMDb("title/\(id)") }
            else if let u = URL(string: "https://www.imdb.com/find/?q=\(q)") { UIApplication.shared.open(u) }
        case .rt, .pop:
            let u = e?.rtURL.flatMap(URL.init(string:)) ?? URL(string: "https://www.rottentomatoes.com/search?search=\(q)")
            if let u { UIApplication.shared.open(u) }
        case .tmdb:
            if let kind, let tmdbID, let u = URL(string: "https://www.themoviedb.org/\(kind)/\(tmdbID)") { UIApplication.shared.open(u) }
        }
    }
}

/// Opens imdb.com/<path> in the IMDb app if it's installed, otherwise in Safari.
@MainActor func openIMDb(_ path: String) {
    guard let app = URL(string: "imdb:///\(path)/"), let web = URL(string: "https://www.imdb.com/\(path)/") else { return }
    UIApplication.shared.open(app, options: [:]) { ok in
        if !ok { UIApplication.shared.open(web) }
    }
}

/// A person's IMDb page: their TMDB id (or name, through Seerr) → IMDb id; IMDb search if that fails.
@MainActor func openPersonIMDb(_ app: AppState, tmdbID: Int?, name: String) {
    Task { @MainActor in
        var imdbID: String?
        if let c = seerr(app) {
            var pid = tmdbID
            if pid == nil { pid = try? await c.findPerson(name) }
            if let pid, let d = try? await c.call("GET", "/person/\(pid)") as? [String: Any] {
                imdbID = d["imdbId"] as? String
            }
        }
        if let imdbID, !imdbID.isEmpty { openIMDb("name/\(imdbID)") }
        else if let q = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                let u = URL(string: "https://www.imdb.com/find/?q=\(q)&s=nm") { UIApplication.shared.open(u, options: [:], completionHandler: nil) }
    }
}

struct RatingBadge: View {
    let kind: RatingKind
    let value: Double
    var size: CGFloat = 11

    var body: some View {
        Text(kind.text(value))
            .font(.system(size: size, weight: .heavy))
            .foregroundColor(kind.colors.fg)
            .lineLimit(1).fixedSize()
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(kind.colors.bg))
    }
}

/// The badges Settings say to show, in Seerr's order; each opens its site. Fills in as Seerr answers.
struct RatingRow: View {
    @EnvironmentObject var app: AppState
    @ObservedObject private var store = RatingsStore.shared
    @ObservedObject private var imdb = IMDbRatings.shared
    let source: RatingSource
    var size: CGFloat = 12

    var body: some View {
        let sc = source.scores()
        let _ = store.version + imdb.version
        HStack(spacing: 6) {
            ForEach(RatingSettings.shown.filter { sc[$0] != nil }, id: \.self) { k in
                Button { source.open(k) } label: { RatingBadge(kind: k, value: sc[k] ?? 0, size: size) }
                    .buttonStyle(PlainButtonStyle())
            }
        }
        .onAppear { store.want(source.kind, source.tmdbID, client: seerr(app)) }
    }
}

/// The poster badge (top left): the one score picked in Settings.
struct PosterRating: View {
    @EnvironmentObject var app: AppState
    @ObservedObject private var store = RatingsStore.shared
    @ObservedObject private var imdb = IMDbRatings.shared
    let source: RatingSource
    var size: CGFloat = 11

    var body: some View {
        let _ = store.version + imdb.version
        if let k = RatingSettings.poster {
            let v = source.scores()[k]
            if let v {
                RatingBadge(kind: k, value: v, size: size)
            } else if k != .imdb {
                Color.clear.frame(width: 1, height: 1)
                    .onAppear { store.want(source.kind, source.tmdbID, client: seerr(app)) }
            }
        }
    }
}

/// Settings → Ratings.
struct RatingsSettingsSection: View {
    @AppStorage(RatingSettings.shownKey) private var shownRaw = "rt,pop,imdb,tmdb"
    @AppStorage(RatingSettings.posterKey) private var poster = "imdb"

    var body: some View {
        Section(header: Text("Ratings"),
                footer: Text("Which scores title pages show (tap one to open that site), and which one goes on posters. "
                             + "Rotten Tomatoes and TMDB come from Seerr.")) {
            ForEach(RatingKind.allCases, id: \.self) { k in
                Toggle(k.name, isOn: Binding(
                    get: { shownRaw.split(separator: ",").contains(Substring(k.rawValue)) },
                    set: { on in
                        var set = Set(shownRaw.split(separator: ",").map(String.init))
                        if on { set.insert(k.rawValue) } else { set.remove(k.rawValue) }
                        shownRaw = RatingKind.allCases.map(\.rawValue).filter { set.contains($0) }.joined(separator: ",")
                    }))
            }
            Picker("On posters", selection: $poster) {
                Text("Nothing").tag("none")
                ForEach(RatingKind.allCases, id: \.self) { k in Text(k.name).tag(k.rawValue) }
            }
        }
    }
}
