import Foundation

// MARK: - Lenient value helpers

/// Plex sometimes sends IDs as numbers and sometimes as strings. This accepts either.
struct FlexString: Codable, Hashable {
    let value: String

    init(_ value: String) { self.value = value }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) {
            value = s
        } else if let i = try? c.decode(Int.self) {
            value = String(i)
        } else if let d = try? c.decode(Double.self) {
            value = String(Int(d))
        } else {
            value = ""
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(value)
    }
}

/// A number Plex may send as a number or as text.
struct FlexDouble: Decodable, Hashable {
    let value: Double?
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let d = try? c.decode(Double.self) { value = d }
        else if let s = try? c.decode(String.self) { value = Double(s) }
        else { value = nil }
    }
}

/// One rating Plex lists for an item (IMDb, Rotten Tomatoes, TMDB…).
struct PlexRatingEntry: Decodable, Hashable {
    let image: String?
    let value: FlexDouble?
    let type: String?      // critic / audience
}

/// Plex sends some flags as true/false and others as 0/1. This accepts either.
struct FlexBool: Decodable, Hashable {
    let value: Bool
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { value = b }
        else if let i = try? c.decode(Int.self) { value = i != 0 }
        else if let s = try? c.decode(String.self) { value = s == "1" || s.lowercased() == "true" }
        else { value = false }
    }
}

/// A subtitle the Plex server found online (OpenSubtitles etc.).
struct OnlineSubtitle: Decodable, Hashable, Identifiable {
    let key: String?
    let providerTitle: String?
    let title: String?
    let displayTitle: String?
    let format: String?
    let codec: String?
    let languageCode: String?
    let score: FlexString?
    let perfectMatch: FlexBool?
    let hearingImpaired: FlexBool?
    let forced: FlexBool?

    var id: String { key ?? UUID().uuidString }
    var name: String { title ?? displayTitle ?? "Subtitle" }
    var isPerfect: Bool { perfectMatch?.value ?? false }
    var scoreValue: Double { Double(score?.value ?? "") ?? 0 }
    var details: String {
        var bits: [String] = []
        if let p = providerTitle, !p.isEmpty { bits.append(p) }
        if let f = (format ?? codec), !f.isEmpty { bits.append(f.uppercased()) }
        if hearingImpaired?.value == true { bits.append("SDH") }
        if forced?.value == true { bits.append("Forced") }
        if let s = score?.value, !s.isEmpty { bits.append("match \(s)") }
        return bits.joined(separator: "  ·  ")
    }
}

struct OnlineSubtitleContainer: Decodable {
    let Stream: [OnlineSubtitle]?
}

// MARK: - Containers

struct PlexResponse<T: Decodable>: Decodable {
    let MediaContainer: T
}

struct MetadataContainer: Decodable {
    let size: Int?
    let totalSize: Int?
    let Metadata: [PlexItem]?
}

struct SectionsContainer: Decodable {
    let Directory: [PlexSection]?
}

struct HubsContainer: Decodable {
    let Hub: [PlexHub]?
}

// MARK: - Library sections

struct PlexSection: Decodable, Identifiable, Hashable {
    let key: String
    let title: String
    let type: String

    var id: String { key }
    var isVideo: Bool { type == "movie" || type == "show" }
}

// MARK: - Hubs

struct PlexHub: Decodable, Identifiable {
    let hubIdentifier: String?
    let title: String?
    let type: String?
    let key: String?
    let Metadata: [PlexItem]?

    var id: String { hubIdentifier ?? title ?? UUID().uuidString }
}

// MARK: - Items

struct PlexPart: Decodable, Hashable {
    let id: Int?
    let key: String?
    /// The file's path on the server.
    let file: String?
    /// Only with checkFiles=1: false when the file is gone (Plex still lists it until its trash is emptied).
    let exists: Bool?
    let container: String?
    let duration: Int?
    let size: Int64?
    let Stream: [PlexStream]?
}

/// One audio / video / subtitle stream inside (or next to) a file.
struct PlexStream: Decodable, Hashable {
    let id: Int?
    let streamType: Int?
    let key: String?
    let languageCode: String?
    let language: String?
    let displayTitle: String?
    let title: String?
    let forced: Bool?
    let selected: FlexBool?

    var isSelected: Bool { selected?.value ?? false }

    /// A subtitle file stored next to the video (.srt etc.), as opposed to one inside it.
    var isExternalSubtitle: Bool { streamType == 3 && key != nil }
    var label: String { displayTitle ?? title ?? language ?? "External subtitles" }
}

/// Intro / credits position that the Plex server detected.
struct PlexMarker: Decodable, Hashable {
    let type: String?
    let startTimeOffset: Int?
    let endTimeOffset: Int?

    var start: Double { Double(startTimeOffset ?? 0) / 1000 }
    var end: Double { Double(endTimeOffset ?? startTimeOffset ?? 0) / 1000 }
    var isIntro: Bool { type == "intro" }
    var isCredits: Bool { type == "credits" }
}

struct PlexMedia: Decodable, Hashable {
    let id: Int?
    let container: String?
    let videoCodec: String?
    let audioCodec: String?
    let audioChannels: Int?
    let videoResolution: String?
    let videoDynamicRange: String?
    let bitrate: Int?
    let width: Int?
    let height: Int?
    let Part: [PlexPart]?
}

/// Genre, director, etc. Plex sends these as [{"tag": "Drama"}, ...].
struct PlexTag: Decodable, Hashable {
    let tag: String
}

struct PlexRole: Decodable, Hashable {
    let tag: String
    let role: String?
    let thumb: String?
}

struct PlexGuid: Decodable, Hashable {
    let id: String
}

struct PlexItem: Decodable, Identifiable, Hashable {
    let ratingKey: FlexString
    let key: String?
    let type: String?
    let title: String?
    let summary: String?
    let year: Int?
    let thumb: String?
    let art: String?
    let parentThumb: String?
    let grandparentThumb: String?
    let grandparentTitle: String?
    let parentTitle: String?
    let grandparentRatingKey: FlexString?
    let parentRatingKey: FlexString?
    let index: Int?
    let parentIndex: Int?
    let duration: Int?
    let viewOffset: Int?
    let viewCount: Int?
    let leafCount: Int?
    let viewedLeafCount: Int?
    let librarySectionID: FlexString?
    let addedAt: Int?
    let contentRating: String?
    let audienceRating: Double?
    let rating: Double?
    let audienceRatingImage: String?
    let ratingImage: String?
    let Rating: [PlexRatingEntry]?
    let tagline: String?
    let studio: String?
    let grandparentArt: String?
    let childCount: Int?
    let Media: [PlexMedia]?
    let Genre: [PlexTag]?
    let Director: [PlexTag]?
    let Writer: [PlexTag]?
    let Role: [PlexRole]?
    let Guid: [PlexGuid]?
    let guid: String?
    let originallyAvailableAt: String?
    let Marker: [PlexMarker]?

    var id: String { ratingKey.value }

    var tmdbID: Int? {
        Guid?.first(where: { $0.id.hasPrefix("tmdb://") }).flatMap { Int($0.id.dropFirst(7)) }
    }

    /// "Aug 12, 2026": when it first aired / came out.
    var airDate: String? {
        guard let s = originallyAvailableAt, !s.isEmpty else { return nil }
        let r = niceDate(s)
        return r == s ? nil : r
    }

    /// tt1234567, from the Guid list (asked for with includeGuids=1).
    var imdbID: String? {
        if let g = Guid?.first(where: { $0.id.hasPrefix("imdb://") }) { return String(g.id.dropFirst(7)) }
        if let g = guid, let r = g.range(of: "imdb://") {   // old-style agent: com.plexapp.agents.imdb://tt123?lang=en
            return String(g[r.upperBound...].prefix { $0 != "?" })
        }
        return nil
    }

    /// The IMDb score: from IMDb's daily ratings file (every library, every episode), otherwise whatever the
    /// server has (library's ratings source set to IMDb).
    var imdbRating: Double? {
        if let v = IMDbRatings.shared.rating(imdbID) { return v }
        if let r = Rating?.first(where: { ($0.image ?? "").hasPrefix("imdb://") }), let v = r.value?.value { return v }
        if (audienceRatingImage ?? "").hasPrefix("imdb://"), let v = audienceRating { return v }
        if (ratingImage ?? "").hasPrefix("imdb://"), let v = rating { return v }
        return nil
    }

    var isPlayable: Bool { type == "movie" || type == "episode" }

    /// The show an episode or season belongs to.
    var showKey: String? {
        if type == "episode" { return grandparentRatingKey?.value }
        if type == "season" { return parentRatingKey?.value }
        return nil
    }

    /// The season an episode belongs to.
    var seasonKey: String? { type == "episode" ? parentRatingKey?.value : nil }

    /// Title line shown under a poster.
    var displayTitle: String {
        if type == "episode", let show = grandparentTitle { return show }
        return title ?? "Untitled"
    }

    /// Second line, e.g. "S2 · E5 · Episode name" or the year.
    var displaySubtitle: String? {
        if type == "episode" {
            var parts: [String] = []
            if let s = parentIndex { parts.append("S\(s)") }
            if let e = index { parts.append("E\(e)") }
            if let t = title { parts.append(t) }
            return parts.joined(separator: " · ")
        }
        if type == "season", let show = parentTitle { return show }
        let parts = [year.map { String($0) }, contentRating].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Poster artwork: show poster for episodes looks better in rows.
    var posterPath: String? {
        if type == "episode" { return grandparentThumb ?? parentThumb ?? thumb }
        return thumb ?? parentThumb
    }

    /// 0...1 progress for the bar under Continue Watching posters.
    var progress: Double? {
        guard let off = viewOffset, let dur = duration, dur > 0, off > 0 else { return nil }
        return min(max(Double(off) / Double(dur), 0), 1)
    }

    var isWatched: Bool {
        if let leafs = leafCount, let viewed = viewedLeafCount { return leafs > 0 && viewed >= leafs }
        return (viewCount ?? 0) > 0
    }

    /// The version Ice plays (picked by PlexClient.chooseVersion: the one Plex will really send). Not in Plex's JSON.
    var chosenMedia: Int? = nil
    var chosenMedium: PlexMedia? {
        guard let m = Media, !m.isEmpty else { return nil }
        let i = chosenMedia ?? 0
        return i >= 0 && i < m.count ? m[i] : m[0]
    }
    var firstPart: PlexPart? { chosenMedium?.Part?.first }
    var container: String? { chosenMedium?.container ?? firstPart?.container }

    static func == (lhs: PlexItem, rhs: PlexItem) -> Bool { lhs.ratingKey == rhs.ratingKey }
    func hash(into hasher: inout Hasher) { hasher.combine(ratingKey) }
}

// MARK: - plex.tv

struct PlexPin: Decodable {
    let id: Int
    let code: String
    let authToken: String?
}

struct PlexResource: Decodable, Identifiable {
    let name: String
    let provides: String?
    let clientIdentifier: String
    let accessToken: String?
    let owned: Bool?
    let connections: [PlexConnection]?

    var id: String { clientIdentifier }
    var isServer: Bool { (provides ?? "").contains("server") }
}

struct PlexConnection: Decodable, Hashable {
    let uri: String
    let local: Bool?
    let relay: Bool?
}

/// The server we've picked, saved between launches.
struct SavedServer: Codable, Equatable {
    let name: String
    let clientIdentifier: String
    let accessToken: String
    let baseURL: String
    /// All known connection URIs so we can fail over when the truck moves between networks.
    let allURIs: [String]
}
