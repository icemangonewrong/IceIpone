import Foundation

/// Replace a bad copy: Radarr (movies) and Sonarr (episodes), straight from Ice. Same steps as the Windows app:
///
/// 1. Find the movie / episode and the exact file Plex has (matched by file name).
/// 2. Find the download that file came from (the import of this file, then the grab with the same download id).
///    If it can't be found, nothing is blocklisted, and the confirmation says so.
/// 3. Delete the file (first: with upgrades off, nothing new is grabbed or imported while it's there).
/// 4. Mark that download failed (blocklist), then check the blocklist really has it.
/// 5. Search, or grab the release picked from the list.
///
/// Addresses and API keys come from Seerr (Ice is signed in there and Seerr knows them; the container name
/// Seerr uses is swapped for Seerr's own host). Settings can override.
struct ArrError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct ArrServer {
    let kind: String      // "radarr" / "sonarr"
    let name: String
    let base: String
    let key: String

    @discardableResult
    func call(_ method: String, _ path: String, query: [String: String] = [:], body: Any? = nil,
              timeout: TimeInterval = 20) async throws -> Any {
        guard var comps = URLComponents(string: base + "/api/v3" + path) else { throw ArrError(message: "Bad \(name) address.") }
        if !query.isEmpty { comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let url = comps.url else { throw ArrError(message: "Bad \(name) address.") }
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.timeoutInterval = timeout
        r.setValue(key, forHTTPHeaderField: "X-Api-Key")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data, resp: URLResponse
        do { (data, resp) = try await URLSession.shared.dataCompat(for: r) } catch {
            throw ArrError(message: "Can't reach \(name) at \(base).")
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { throw ArrError(message: "\(name) didn't accept the API key.") }
        if code >= 400 {
            var msg = ""
            if let j = try? JSONSerialization.jsonObject(with: data) {
                if let a = j as? [[String: Any]], let m = a.first?["errorMessage"] as? String { msg = m }
                if let d = j as? [String: Any], let m = d["message"] as? String { msg = m }
            }
            throw ArrError(message: "\(name) said \(code)\(msg.isEmpty ? "" : ": " + msg).")
        }
        if data.isEmpty { return [String: Any]() }
        return (try? JSONSerialization.jsonObject(with: data)) ?? [String: Any]()
    }
}

struct ArrTarget {
    let arr: ArrServer
    let title: String
    let fileID: Int
    let fileName: String
    var movieID = 0
    var seriesID = 0
    var episodeID = 0
    var season = 0
    var grab: [String: Any]? = nil
    var grabCount = 1
    var note = ""
    var release: String { grab?["sourceTitle"] as? String ?? "" }
}

struct ArrRelease: Identifiable {
    let id = UUID()
    let raw: [String: Any]
    let title: String
    let quality: String
    let size: Int64
    let indexer: String
    let age: String
    let blocked: Bool
    let same: Bool
    let notes: String
}

enum Arr {
    static let urlKeys = ["radarr": ("radarrUrl", "radarrKey"), "sonarr": ("sonarrUrl", "sonarrKey")]
    private static var cache: (at: Date, list: [ArrServer])?

    static func name(_ p: Any?) -> String {
        ((p as? String) ?? "").replacingOccurrences(of: "\\", with: "/").components(separatedBy: "/").last ?? ""
    }
    private static func int(_ v: Any?) -> Int { (v as? Int) ?? Int((v as? String) ?? "") ?? Int((v as? Double) ?? 0) }
    private static func isType(_ h: [String: Any], _ names: [String]) -> Bool {
        names.contains("\(h["eventType"] ?? "")")
    }

    static func forget() { cache = nil }

    /// Settings first (if filled in), then whatever Seerr knows. Remembered for 10 minutes.
    static func servers(seerr: SeerrClient?) async -> [ArrServer] {
        if let c = cache, Date().timeIntervalSince(c.at) < 600, !c.list.isEmpty { return c.list }
        var out: [ArrServer] = []
        for (kind, keys) in urlKeys {
            var u = (UserDefaults.standard.string(forKey: keys.0) ?? "").trimmingCharacters(in: .whitespaces)
            let k = (UserDefaults.standard.string(forKey: keys.1) ?? "").trimmingCharacters(in: .whitespaces)
            while u.hasSuffix("/") { u.removeLast() }
            if !u.isEmpty, !k.isEmpty {
                out.append(ArrServer(kind: kind, name: kind.capitalized, base: u.contains("://") ? u : "http://" + u, key: k))
            }
        }
        let have = Set(out.map(\.kind))
        if let seerr {
            let seerrHost = URLComponents(string: seerr.base)?.host
            for kind in ["radarr", "sonarr"] where !have.contains(kind) {
                guard let rows = (try? await seerr.call("GET", "/settings/\(kind)")) as? [[String: Any]] else {
                    IceLog.info("Replace: couldn't read \(kind) settings from Seerr")
                    continue
                }
                for r in rows {
                    guard let key = r["apiKey"] as? String, !key.isEmpty else { continue }
                    let port = int(r["port"]) == 0 ? (kind == "radarr" ? 7878 : 8989) : int(r["port"])
                    let scheme = (r["useSsl"] as? Bool) == true ? "https" : "http"
                    var path = ((r["baseUrl"] as? String) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    if !path.isEmpty { path = "/" + path }
                    var hosts: [String] = []
                    for h in [seerrHost, r["hostname"] as? String] { if let h, !h.isEmpty, !hosts.contains(h) { hosts.append(h) } }
                    let nm = (r["name"] as? String) ?? kind.capitalized
                    var found = false
                    for h in hosts {
                        let a = ArrServer(kind: kind, name: nm, base: "\(scheme)://\(h):\(port)\(path)", key: key)
                        if (try? await a.call("GET", "/system/status", timeout: 6)) != nil { out.append(a); found = true; break }
                    }
                    if !found { IceLog.info("Replace: \(nm) (from Seerr) didn't answer at any address") }
                }
            }
        }
        cache = (Date(), out)
        IceLog.info("Replace: servers " + (out.isEmpty ? "none" : out.map { "\($0.name) \($0.base)" }.joined(separator: ", ")))
        return out
    }

    private static func findGrab(_ history: [[String: Any]], fileName: String, scene: String,
                                 episodeID: Int = 0) -> ([String: Any]?, Int, String) {
        let imports = history.filter { isType($0, ["downloadFolderImported", "3"]) && (episodeID == 0 || int($0["episodeId"]) == episodeID) }
        let want = fileName.lowercased()
        let imp = imports.first { name(($0["data"] as? [String: Any])?["importedPath"]).lowercased() == want }
        let grabs = history.filter { isType($0, ["grabbed", "1"]) }
        func count(_ g: [[String: Any]]) -> Int { max(Set(g.map { int($0["episodeId"]) }).count, 1) }
        if let imp, let dl = imp["downloadId"] as? String, !dl.isEmpty {
            let g = grabs.filter { ($0["downloadId"] as? String) == dl }
            if let first = g.first { return (first, count(g), "") }
            return (nil, 1, "Radarr/Sonarr has the import of this file but not the grab it came from.")
        }
        if !scene.isEmpty {
            let g = grabs.filter { (($0["sourceTitle"] as? String) ?? "").lowercased() == scene.lowercased() }
            if let first = g.first { return (first, count(g), "") }
        }
        if imp != nil { return (nil, 1, "This file's download has no download id, so it can't be traced to a grab.") }
        return (nil, 1, "There's no record of the download this file came from (added by hand?).")
    }

    /// Finds the exact file to replace. `show` is the episode's show (for its TVDB id).
    static func find(_ item: PlexItem, show: PlexItem?, seerr: SeerrClient?) async throws -> ArrTarget {
        guard item.type == "movie" || item.type == "episode" else { throw ArrError(message: "Only movies and episodes can be replaced.") }
        let raw = [name(item.firstPart?.file)] + (item.Media ?? []).map { name($0.Part?.first?.file) }
        var names: [String] = []
        for n in raw where !n.isEmpty && !names.contains(n) { names.append(n) }
        guard !names.isEmpty else { throw ArrError(message: "Plex didn't say which file this is.") }
        let low = Set(names.map { $0.lowercased() })
        let kind = item.type == "movie" ? "radarr" : "sonarr"
        let arrs = await servers(seerr: seerr).filter { $0.kind == kind }
        guard !arrs.isEmpty else {
            throw ArrError(message: "No \(kind.capitalized) found. Ice gets it from Seerr (set Seerr up in Settings), or fill in \(kind.capitalized) under Settings → Replace copies.")
        }
        if item.type == "movie" {
            guard let tmdb = item.tmdbID else { throw ArrError(message: "Plex has no TMDB id for this movie, so Radarr can't be matched to it.") }
            var hits: [(ArrServer, [String: Any])] = []
            for a in arrs {
                if let rows = try? await a.call("GET", "/movie", query: ["tmdbId": String(tmdb)]) as? [[String: Any]] {
                    hits += rows.map { (a, $0) }
                }
            }
            guard !hits.isEmpty else { throw ArrError(message: "Radarr doesn't have this movie.") }
            for (a, m) in hits {
                guard let f = m["movieFile"] as? [String: Any] else { continue }
                let fname = name(f["relativePath"] ?? f["path"])
                guard low.contains(fname.lowercased()) else { continue }
                var t = ArrTarget(arr: a, title: "\(m["title"] ?? "") (\(m["year"] ?? ""))", fileID: int(f["id"]),
                                  fileName: fname, movieID: int(m["id"]))
                let hist = (try await a.call("GET", "/history/movie", query: ["movieId": String(t.movieID)])) as? [[String: Any]] ?? []
                (t.grab, t.grabCount, t.note) = findGrab(hist, fileName: fname, scene: f["sceneName"] as? String ?? "")
                return t
            }
            if let other = hits.compactMap({ ($0.1["movieFile"] as? [String: Any]).map { name($0["relativePath"]) } }).first {
                throw ArrError(message: "Radarr's file for this movie (\(other)) isn't one Plex has (\(names.joined(separator: ", "))). Plex may not have caught up yet.")
            }
            throw ArrError(message: "Radarr has this movie but no file for it.")
        }
        guard let tvdb = show?.Guid?.first(where: { $0.id.hasPrefix("tvdb://") }).flatMap({ Int($0.id.dropFirst(7)) }) else {
            throw ArrError(message: "Plex has no TVDB id for this show, so Sonarr can't be matched to it.")
        }
        let season = item.parentIndex ?? 0, number = item.index ?? 0
        for a in arrs {
            guard let series = try? await a.call("GET", "/series", query: ["tvdbId": String(tvdb)]) as? [[String: Any]] else { continue }
            for s in series {
                let sid = int(s["id"])
                let eps = (try await a.call("GET", "/episode", query: ["seriesId": String(sid), "seasonNumber": String(season)])) as? [[String: Any]] ?? []
                guard let ep = eps.first(where: { int($0["episodeNumber"]) == number }), int(ep["episodeFileId"]) > 0 else { continue }
                let f = (try await a.call("GET", "/episodefile/\(int(ep["episodeFileId"]))")) as? [String: Any] ?? [:]
                let fname = name(f["relativePath"] ?? f["path"])
                guard low.contains(fname.lowercased()) else {
                    throw ArrError(message: "Sonarr's file for this episode (\(fname)) isn't one Plex has (\(names.joined(separator: ", "))). Plex may not have caught up yet.")
                }
                var t = ArrTarget(arr: a, title: String(format: "%@ S%02dE%02d", (s["title"] as? String) ?? "", season, number),
                                  fileID: int(f["id"]), fileName: fname, seriesID: sid, episodeID: int(ep["id"]), season: season)
                let hist = (try await a.call("GET", "/history/series", query: ["seriesId": String(sid), "seasonNumber": String(season)])) as? [[String: Any]] ?? []
                (t.grab, t.grabCount, t.note) = findGrab(hist, fileName: fname, scene: f["sceneName"] as? String ?? "", episodeID: t.episodeID)
                if let g = t.grab, let dl = g["downloadId"] as? String {
                    t.grabCount = max(Set(hist.filter { isType($0, ["grabbed", "1"]) && ($0["downloadId"] as? String) == dl }
                        .map { int($0["episodeId"]) }).count, 1)
                }
                return t
            }
        }
        throw ArrError(message: "Sonarr doesn't have a file for this episode.")
    }

    private static let skipReject = ["upgrade", "existing file", "cutoff", "already meets", "already exists", "not wanted in profile"]

    /// Searches the indexers now (can take a couple of minutes). Best first; blocklisted / current copy last.
    static func releases(_ t: ArrTarget) async throws -> [ArrRelease] {
        let q = t.arr.kind == "radarr" ? ["movieId": String(t.movieID)] : ["episodeId": String(t.episodeID)]
        let rows = (try await t.arr.call("GET", "/release", query: q, timeout: 240)) as? [[String: Any]] ?? []
        var out: [(ArrRelease, Bool, Int, Int64)] = []
        for r in rows {
            let rej = (r["rejections"] as? [Any] ?? []).map { x -> String in
                if let d = x as? [String: Any] { return d["reason"] as? String ?? "" }
                return "\(x)"
            }
            let blocked = rej.contains { $0.lowercased().contains("blocklist") }
            let title = r["title"] as? String ?? ""
            let same = !t.release.isEmpty && title.lowercased() == t.release.lowercased()
            var notes: [String] = []
            if same { notes.append("the copy you have now") } else if blocked { notes.append("blocklisted") }
            notes += rej.filter { x in !x.lowercased().contains("blocklist") && !skipReject.contains { x.lowercased().contains($0) } }
            let hours = (r["ageHours"] as? Double) ?? Double(int(r["age"]) * 24)
            let age = hours < 48 ? "\(Int(hours)) h" : (hours < 24 * 365 ? "\(Int(hours / 24)) d" : String(format: "%.1f y", hours / 24 / 365))
            let qn = (((r["quality"] as? [String: Any])?["quality"] as? [String: Any])?["name"] as? String) ?? ""
            let size = (r["size"] as? Int64) ?? Int64((r["size"] as? Double) ?? Double(int(r["size"])))
            let rel = ArrRelease(raw: r, title: title, quality: qn, size: size, indexer: r["indexer"] as? String ?? "",
                                 age: age, blocked: blocked, same: same, notes: notes.joined(separator: "; "))
            out.append((rel, blocked || same, int(r["qualityWeight"]), size))
        }
        out.sort { a, b in
            if a.1 != b.1 { return !a.1 }
            if a.2 != b.2 { return a.2 > b.2 }
            return a.3 > b.3
        }
        return out.map(\.0)
    }

    /// Delete the file, (grab the pick,) blocklist its download and check the blocklist, then search.
    /// Returns the steps done. Throws at the first step that fails.
    static func replace(_ t: ArrTarget, pick: ArrRelease?) async throws -> [String] {
        let a = t.arr
        var done: [String] = []
        try await a.call("DELETE", (a.kind == "radarr" ? "/moviefile/" : "/episodefile/") + String(t.fileID))
        done.append("Deleted \(t.fileName)")
        IceLog.info("Replace: \(a.name) deleted file \(t.fileID) (\(t.fileName))")
        if let pick {
            try await a.call("POST", "/release", body: ["guid": pick.raw["guid"] ?? "", "indexerId": pick.raw["indexerId"] ?? 0] as [String: Any], timeout: 60)
            done.append("Grabbed \(pick.title)")
            IceLog.info("Replace: grabbed picked release \(pick.title)")
        }
        if let g = t.grab {
            try await a.call("POST", "/history/failed/\(int(g["id"]))")
            IceLog.info("Replace: \(a.name) marked failed history \(int(g["id"])) (\(t.release))")
            var ok = false
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if await onBlocklist(t) { ok = true; break }
            }
            guard ok else {
                throw ArrError(message: "\(a.name) was told to mark it failed, but \"\(t.release)\" isn't on its blocklist. The file is already deleted; nothing new was searched for.")
            }
            done.append("Blocklisted \(t.release)")
        } else {
            done.append("Not blocklisted: " + (t.note.isEmpty ? "its download wasn't found" : t.note))
        }
        if pick == nil {
            if a.kind == "radarr" {
                try await a.call("POST", "/command", body: ["name": "MoviesSearch", "movieIds": [t.movieID]] as [String: Any])
            } else {
                try await a.call("POST", "/command", body: ["name": "EpisodeSearch", "episodeIds": [t.episodeID]] as [String: Any])
            }
            done.append("Searching for another copy")
        }
        IceLog.info("Replace: done: " + done.joined(separator: "; "))
        return done
    }

    private static func onBlocklist(_ t: ArrTarget) async -> Bool {
        guard let d = try? await t.arr.call("GET", "/blocklist", query: ["page": "1", "pageSize": "50", "sortKey": "date",
                                                                        "sortDirection": "descending"]) as? [String: Any],
              let rows = d["records"] as? [[String: Any]] else { return false }
        let want = t.release.lowercased()
        return rows.contains { r in
            guard ((r["sourceTitle"] as? String) ?? "").lowercased() == want else { return false }
            if t.arr.kind == "radarr", let m = r["movieId"], !(m is NSNull) { return int(m) == t.movieID }
            if t.arr.kind == "sonarr", let s = r["seriesId"], !(s is NSNull) { return int(s) == t.seriesID }
            return true
        }
    }

    /// Where the new copy is: "" (nothing yet), "Grabbed: …", or "Ready: …" once imported.
    static func status(_ t: ArrTarget, since: Date) async -> String {
        let a = t.arr
        var hist: [[String: Any]] = []
        if a.kind == "radarr" {
            guard let m = try? await a.call("GET", "/movie/\(t.movieID)") as? [String: Any] else { return "" }
            if let f = m["movieFile"] as? [String: Any], int(f["id"]) != t.fileID, int(f["id"]) != 0 {
                return "Ready: " + name(f["relativePath"])
            }
            hist = (try? await a.call("GET", "/history/movie", query: ["movieId": String(t.movieID), "eventType": "1"])) as? [[String: Any]] ?? []
        } else {
            guard let e = try? await a.call("GET", "/episode/\(t.episodeID)") as? [String: Any] else { return "" }
            let fid = int(e["episodeFileId"])
            if fid != 0, fid != t.fileID {
                let f = (try? await a.call("GET", "/episodefile/\(fid)")) as? [String: Any] ?? [:]
                return "Ready: " + name(f["relativePath"])
            }
            hist = ((try? await a.call("GET", "/history/series", query: ["seriesId": String(t.seriesID), "seasonNumber": String(t.season)])) as? [[String: Any]] ?? [])
                .filter { int($0["episodeId"]) == t.episodeID }
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso2 = ISO8601DateFormatter()
        for h in hist where isType(h, ["grabbed", "1"]) {
            let s = h["date"] as? String ?? ""
            if let d = iso.date(from: s) ?? iso2.date(from: s), d >= since.addingTimeInterval(-5) {
                return "Grabbed: " + (h["sourceTitle"] as? String ?? "")
            }
        }
        return ""
    }

    static func sizeText(_ n: Int64) -> String {
        n >= 1_000_000_000 ? String(format: "%.1f GB", Double(n) / 1e9) : String(format: "%.0f MB", Double(n) / 1e6)
    }

    /// Once the new copy is in: wait for Plex to list it, then remove the deleted copy's version from Plex (only that
    /// exact file name, only if its file is confirmed gone and another version is there).
    static func tidyPlex(_ client: PlexClient, key: String, goneName: String) async -> String {
        await client.refreshItem(key)
        for _ in 0..<18 {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let it = try? await client.metadata(key, checkFiles: true) else { continue }
            let media = it.Media ?? []
            let alive = media.filter { $0.Part?.first?.exists != false && name($0.Part?.first?.file) != goneName }
            let dead = media.filter { name($0.Part?.first?.file) == goneName && $0.Part?.first?.exists == false }
            if alive.isEmpty { continue }
            for m in dead {
                guard let id = m.id else { continue }
                do {
                    try await client.deleteVersion(itemKey: key, mediaID: id)
                    IceLog.info("Replace: removed the deleted copy \(goneName) (media \(id)) from Plex")
                } catch {
                    return "Plex has the new copy, but removing the old one failed (\(error.localizedDescription)). It goes at 1 AM."
                }
            }
            return "Plex has the new copy. Ready to play."
        }
        return "Plex hasn't listed the new copy yet. It should show up within a few minutes."
    }
}
