import Foundation
import SwiftUI
import UIKit

/// One video kept on the phone (or waiting its turn to be).
struct DownloadEntry: Codable, Identifiable, Equatable {
    enum State: String, Codable { case queued, downloading, done, failed }

    var id: String { key }
    let key: String
    var title: String
    var type: String                 // "movie" or "episode"
    var showTitle: String?
    var showKey: String?
    var seasonKey: String?
    var season: Int?
    var episode: Int?
    var thumb: String?
    var showThumb: String?
    var partKey: String
    var size: Int64
    var container: String?
    var duration: Int?
    var viewOffset: Int?
    var state: State
    var received: Int64
    var note: String?
    var added: Date
    /// Where it last broke off, and how many times in a row at about that spot (a damaged file on the server).
    var failPos: Int64?
    var failCount: Int?
    /// Finished downloads that came out a different size than the video (re-checked with Plex once).
    var sizeRetries: Int?

    var fraction: Double { size > 0 ? min(Double(received) / Double(size), 1) : 0 }
    var fileName: String { "\(key).\(container ?? "mkv")" }

    /// A Plex item built from what was saved, so a downloaded video plays (and shows) with no connection.
    func asItem() -> PlexItem? {
        var d: [String: Any] = ["ratingKey": key, "type": type, "title": title, "key": "/library/metadata/\(key)"]
        if let showTitle { d["grandparentTitle"] = showTitle }
        if let showKey { d["grandparentRatingKey"] = showKey }
        if let seasonKey { d["parentRatingKey"] = seasonKey }
        if let season { d["parentIndex"] = season }
        if let episode { d["index"] = episode }
        if let thumb { d["thumb"] = thumb }
        if let showThumb { d["grandparentThumb"] = showThumb }
        if let duration { d["duration"] = duration }
        if let viewOffset, viewOffset > 0 { d["viewOffset"] = viewOffset }
        var part: [String: Any] = ["key": partKey, "size": size]
        if let container { part["container"] = container }
        var media: [String: Any] = ["Part": [part]]
        if let container { media["container"] = container }
        d["Media"] = [media]
        guard let data = try? JSONSerialization.data(withJSONObject: d) else { return nil }
        return try? JSONDecoder().decode(PlexItem.self, from: data)
    }
}

/// Downloads, one at a time in exactly the order you asked for them. Uses an iOS background download, so a
/// download keeps going while Ice is in the background (and is picked up again after Ice was closed).
@MainActor
final class Downloads: NSObject, ObservableObject {
    static let shared = Downloads()

    @Published private(set) var entries: [DownloadEntry] = []
    weak var client: PlexClient?
    /// Handed over by iOS when it wakes Ice to finish background downloads.
    var backgroundCompletion: (() -> Void)?

    static let sessionID = "com.iceman.ice.downloads"
    private var session: URLSession!
    private var currentTask: URLSessionDownloadTask?
    private var currentKey: String?
    /// The one transfer that counts; callbacks from a cancelled/replaced one are ignored.
    private var currentID: Int?
    private var retryAt: Date?
    private var lastSave = Date.distantPast

    nonisolated static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var dir = base.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true      // big videos: not in iCloud backups
        try? dir.setResourceValues(rv)
        return dir
    }()
    private static var listFile: URL { folder.appendingPathComponent("downloads.json") }
    private static func resumeFile(_ key: String) -> URL { folder.appendingPathComponent("\(key).resume") }
    func fileURL(_ e: DownloadEntry) -> URL { Self.folder.appendingPathComponent(e.fileName) }

    override init() {
        super.init()
        // Leftovers from a transfer that finished while Ice was being closed.
        for f in (try? FileManager.default.contentsOfDirectory(atPath: Self.folder.path)) ?? [] where f.hasSuffix(".staged") {
            try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(f))
        }
        if let data = try? Data(contentsOf: Self.listFile),
           let saved = try? JSONDecoder().decode([DownloadEntry].self, from: data) {
            entries = saved.map { e in
                var e = e
                if e.state == .downloading { e.state = .queued }   // picked up again below
                if e.state == .done && !FileManager.default.fileExists(atPath: fileURL(e).path) {
                    e.state = .queued; e.received = 0                // file went missing: get it again
                }
                return e
            }
        }
        let cfg = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        cfg.isDiscretionary = false
        cfg.sessionSendsLaunchEvents = true
        cfg.allowsCellularAccess = true
        cfg.timeoutIntervalForRequest = 60
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: OperationQueue.main)
        // A download iOS was still doing for us when Ice was closed: carry on with it.
        session.getAllTasks { tasks in
            Task { @MainActor in
                for t in tasks {
                    guard let dt = t as? URLSessionDownloadTask, let key = t.taskDescription else { continue }
                    if self.currentTask == nil, let i = self.entries.firstIndex(where: { $0.key == key }) {
                        self.currentTask = dt
                        self.currentKey = key
                        self.currentID = dt.taskIdentifier
                        self.entries[i].state = .downloading
                    } else {
                        t.cancel()
                    }
                }
                self.pump()
            }
        }
    }

    // MARK: - Asking

    func entry(_ key: String) -> DownloadEntry? { entries.first { $0.key == key } }

    /// The finished copy on the phone, if there is one.
    func localFile(_ key: String) -> URL? {
        guard let e = entry(key), e.state == .done else { return nil }
        let url = fileURL(e)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var usedBytes: Int64 { entries.filter { $0.state == .done }.reduce(0) { $0 + $1.size } }

    // MARK: - Adding / removing

    /// Adds to the end of the line (or nothing, if it's already there).
    func add(_ item: PlexItem, show: PlexItem? = nil) {
        guard entry(item.ratingKey.value) == nil, let part = item.firstPart, let pk = part.key else { return }
        let e = DownloadEntry(
            key: item.ratingKey.value, title: item.title ?? "Video", type: item.type ?? "movie",
            showTitle: item.grandparentTitle ?? show?.title, showKey: item.showKey ?? show?.ratingKey.value,
            seasonKey: item.seasonKey, season: item.parentIndex, episode: item.index,
            thumb: item.thumb, showThumb: item.grandparentThumb ?? show?.thumb,
            partKey: pk, size: part.size ?? 0, container: item.container, duration: item.duration,
            viewOffset: item.viewOffset, state: .queued, received: 0, note: nil, added: Date())
        entries.append(e)
        IceLog.info("Download: added \(describe(e)) (\(entries.filter { $0.state != .done }.count) in line)")
        save()
        pump()
    }

    /// Adds several in the order given (a whole show or season goes in episode order).
    func addAll(_ items: [PlexItem], show: PlexItem? = nil) {
        for it in items { add(it, show: show) }
    }

    func remove(_ key: String) {
        guard let i = entries.firstIndex(where: { $0.key == key }) else { return }
        let e = entries[i]
        if currentKey == key {
            currentTask?.cancel()
            currentTask = nil
            currentKey = nil
            currentID = nil
        }
        try? FileManager.default.removeItem(at: fileURL(e))
        try? FileManager.default.removeItem(at: Self.resumeFile(key))
        entries.remove(at: i)
        IceLog.info("Download: removed \(describe(e))")
        save()
        pump()
    }

    func removeAll() {
        for e in entries { remove(e.key) }
    }

    /// Drag to change the waiting order (finished ones stay put).
    func move(waiting from: IndexSet, to: Int) {
        var waiting = entries.filter { $0.state != .done }
        let done = entries.filter { $0.state == .done }
        waiting.move(fromOffsets: from, toOffset: to)
        entries = done + waiting
        save()
    }

    func retry(_ key: String) {
        guard let i = entries.firstIndex(where: { $0.key == key }) else { return }
        entries[i].state = .queued
        entries[i].note = nil
        entries[i].failPos = nil
        entries[i].failCount = nil
        retryAt = nil
        save()
        pump()
    }

    /// Keeps the resume spot of a downloaded video up to date, so it resumes right even with no connection.
    func noteProgress(key: String, offsetMs: Int) {
        guard let i = entries.firstIndex(where: { $0.key == key }) else { return }
        entries[i].viewOffset = offsetMs
        save()
    }

    // MARK: - Doing

    /// Starts the first one waiting in line, if nothing is downloading.
    func pump() {
        guard currentTask == nil else { return }
        if let r = retryAt, r > Date() { return }
        guard let i = entries.firstIndex(where: { $0.state == .queued }) else { return }
        let e = entries[i]
        guard let client, let url = client.directURL(partKey: e.partKey) else { return }
        let task: URLSessionDownloadTask
        if let resume = try? Data(contentsOf: Self.resumeFile(e.key)) {
            task = session.downloadTask(withResumeData: resume)
            try? FileManager.default.removeItem(at: Self.resumeFile(e.key))
        } else {
            task = session.downloadTask(with: url)
        }
        task.taskDescription = e.key
        currentTask = task
        currentKey = e.key
        currentID = task.taskIdentifier
        entries[i].state = .downloading
        entries[i].note = nil
        IceLog.info("Download: starting \(describe(e))")
        task.resume()
        save()
    }

    private func describe(_ e: DownloadEntry) -> String {
        if e.type == "episode" {
            return "\(e.showTitle ?? "") S\(e.season ?? 0)E\(e.episode ?? 0) \(e.title)"
        }
        return e.title
    }

    private func save(force: Bool = true) {
        if !force && Date().timeIntervalSince(lastSave) < 5 { return }
        lastSave = Date()
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: Self.listFile, options: .atomic) }
    }

    /// Whether a callback belongs to the transfer that counts: the current one, or — right after iOS relaunched
    /// Ice for a download that finished while it was closed, before anything else started — the one still
    /// waiting for that entry. A cancelled or replaced transfer never counts.
    private func counts(_ id: Int, _ e: DownloadEntry) -> Bool {
        if let cur = currentID { return id == cur }
        return e.state != .done
    }

    fileprivate func progressed(id: Int, key: String, written: Int64, expected: Int64) {
        guard let i = entries.firstIndex(where: { $0.key == key }), counts(id, entries[i]) else { return }
        if entries[i].size <= 0, expected > 0 { entries[i].size = expected }
        // Redraw about once a percent (not on every chunk).
        if written - entries[i].received > max(entries[i].size / 100, 1_000_000) || written >= entries[i].size {
            entries[i].received = written
            save(force: false)
        }
    }

    fileprivate func finished(id: Int, key: String, staged: URL?, error: String?) {
        // Only the current transfer for an entry that still exists may put its file in place.
        guard let i = entries.firstIndex(where: { $0.key == key }), counts(id, entries[i]) else {
            if let staged { try? FileManager.default.removeItem(at: staged) }
            return
        }
        var moved = false
        var note = error
        if let staged {
            let dest = fileURL(entries[i])
            try? FileManager.default.removeItem(at: dest)
            do {
                try FileManager.default.moveItem(at: staged, to: dest)
                moved = true
            } catch let moveError {
                note = "Couldn't save it to the phone (\(moveError.localizedDescription))"
                try? FileManager.default.removeItem(at: staged)
            }
        }
        if !moved, let n = note, n.hasPrefix("Plex answered 5") {
            // A server error for this file: try again later; 5 in a row at the same spot = damaged.
            let pos = entries[i].received
            if let p = entries[i].failPos, abs(p - pos) < 4_000_000 {
                entries[i].failCount = (entries[i].failCount ?? 1) + 1
            } else {
                entries[i].failPos = pos
                entries[i].failCount = 1
            }
            currentTask = nil; currentKey = nil; currentID = nil
            if (entries[i].failCount ?? 0) < 5 {
                entries[i].state = .queued
                entries[i].note = "Plex had a problem with this file; trying again"
                retryAt = Date().addingTimeInterval(30)
                save()
                DispatchQueue.main.asyncAfter(deadline: .now() + 31) { [weak self] in self?.retryAt = nil; self?.pump() }
                return
            }
            entries[i].state = .failed
            entries[i].note = "Failed – file damaged on the server (\(n))"
            IceLog.info("Download: \(describe(entries[i])) failed 5 times (\(n)); marked damaged, next in line")
            save()
            pump()
            return
        }
        if moved {
            // Only a file of exactly the video's size counts as downloaded: a short or empty answer, or a file
            // Plex replaced mid-download, must never sit there as a "done" video that won't play.
            let dest = fileURL(entries[i])
            let actual = ((try? FileManager.default.attributesOfItem(atPath: dest.path)[.size]) as? NSNumber)?.int64Value ?? -1
            let want = entries[i].size
            // An empty file is never a download, even when Plex gave no size to compare with.
            if want > 0 ? actual != want : actual <= 0 {
                try? FileManager.default.removeItem(at: dest)
                try? FileManager.default.removeItem(at: Self.resumeFile(entries[i].key))
                currentTask = nil; currentKey = nil; currentID = nil
                let tries = (entries[i].sizeRetries ?? 0) + 1
                entries[i].sizeRetries = tries
                entries[i].received = 0
                IceLog.info("Download: \(describe(entries[i])) came out \(actual) bytes, the video is \(want) (try \(tries))")
                if tries <= 1 {
                    // Maybe Plex has a different file for it now: take its current file and size, then again.
                    entries[i].state = .queued
                    entries[i].note = "Didn't come out the right size; checking with Plex and trying again"
                    save()
                    let key = entries[i].key
                    Task { @MainActor in
                        if let fresh = try? await self.client?.metadata(key), let part = fresh.firstPart,
                           let pk = part.key, let sz = part.size, sz > 0,
                           let j = self.entries.firstIndex(where: { $0.key == key }),
                           pk != self.entries[j].partKey || sz != self.entries[j].size {
                            IceLog.info("Download: \(self.describe(self.entries[j])) was replaced on Plex (now \(sz) bytes); downloading the new one")
                            self.entries[j].partKey = pk
                            self.entries[j].size = sz
                            self.save()
                        }
                        self.pump()
                    }
                    return
                }
                entries[i].state = .failed
                entries[i].note = want > 0 ? "Downloaded \(actual) bytes but the video is \(want) bytes"
                                           : "The server sent an empty file"
                save()
                pump()
                return
            }
            if want <= 0, actual > 0 { entries[i].size = actual }
            entries[i].sizeRetries = nil
            entries[i].state = .done
            entries[i].received = entries[i].size
            IceLog.info("Download: done \(describe(entries[i]))")
        } else {
            entries[i].state = .failed
            entries[i].note = note ?? "Couldn't save it to the phone"
            IceLog.info("Download: couldn't save \(describe(entries[i])): \(entries[i].note ?? "")")
        }
        currentTask = nil; currentKey = nil; currentID = nil
        save()
        pump()
    }

    fileprivate func failed(id: Int, key: String, error: Error, resumeData: Data?) {
        guard let i = entries.firstIndex(where: { $0.key == key }), counts(id, entries[i]) else { return }
        currentTask = nil; currentKey = nil; currentID = nil
        if let e = error as? URLError, e.code == .cancelled, resumeData == nil {
            pump()
            return     // removed by you
        }
        if let resumeData { try? resumeData.write(to: Self.resumeFile(key)) }
        // Broke off mid-download while the phone had a connection, at the same spot again and again: the file
        // is damaged on the server (missing articles). After 5 times it's marked failed so it doesn't hold up
        // the line. Losing service never counts.
        let offline: Set<URLError.Code> = [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost,
                                           .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed,
                                           .callIsActive, .timedOut]
        let code = (error as? URLError)?.code
        if let code, !offline.contains(code) {
            let pos = entries[i].received
            if let p = entries[i].failPos, abs(p - pos) < 4_000_000 {
                entries[i].failCount = (entries[i].failCount ?? 1) + 1
            } else {
                entries[i].failPos = pos
                entries[i].failCount = 1
            }
            if (entries[i].failCount ?? 0) >= 5 {
                entries[i].state = .failed
                entries[i].note = "Failed – file damaged on the server (stops at \(byteString(pos)))"
                IceLog.info("Download: \(describe(entries[i])) keeps stopping at \(byteString(pos)); marked damaged, next in line")
                try? FileManager.default.removeItem(at: Self.resumeFile(key))
                save()
                pump()
                return
            }
        }
        // No connection / dropped: stays first in line and tries again in 30 s, from where it stopped.
        entries[i].state = .queued
        entries[i].note = "Waiting for a connection"
        IceLog.info("Download: interrupted \(describe(entries[i])) (\(error.localizedDescription)); trying again in 30 s")
        retryAt = Date().addingTimeInterval(30)
        save()
        DispatchQueue.main.asyncAfter(deadline: .now() + 31) { [weak self] in
            self?.retryAt = nil
            self?.pump()
        }
    }
}

extension Downloads: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard let key = downloadTask.taskDescription else { return }
        let id = downloadTask.taskIdentifier
        Task { @MainActor in self.progressed(id: id, key: key, written: totalBytesWritten, expected: totalBytesExpectedToWrite) }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // The temporary file is gone once this returns, so it's moved aside right here (to a name of its own);
        // it only becomes the download once it's checked that this transfer is still the current one.
        guard let key = downloadTask.taskDescription else { return }
        let id = downloadTask.taskIdentifier
        let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        var staged: URL?
        var err: String?
        if (200..<300).contains(code) {
            let s = Downloads.folder.appendingPathComponent("\(key).\(id).staged")
            try? FileManager.default.removeItem(at: s)
            do {
                try FileManager.default.moveItem(at: location, to: s)
                staged = s
            } catch {
                err = "Couldn't save it to the phone (\(error.localizedDescription))"
            }
        } else {
            err = "Plex answered \(code)"
        }
        Task { @MainActor in self.finished(id: id, key: key, staged: staged, error: err) }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let key = task.taskDescription else { return }
        let resume = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let id = task.taskIdentifier
        Task { @MainActor in self.failed(id: id, key: key, error: error, resumeData: resume) }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }
}

// MARK: - UI

/// Size like "1.4 GB".
func byteString(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}

/// The download arrow for one video: asks first, then shows waiting / progress / done.
struct DownloadButton: View {
    @ObservedObject var downloads = Downloads.shared
    let item: PlexItem
    var wide = false

    @State private var asking = false

    private var e: DownloadEntry? { downloads.entry(item.ratingKey.value) }

    var body: some View {
        Button { asking = true } label: { label }
            .buttonStyle(BorderlessButtonStyle())
            .actionSheet(isPresented: $asking) { sheet }
    }

    @ViewBuilder private var label: some View {
        if wide {
            HStack(spacing: 8) {
                icon
                Text(wideText).font(.subheadline.weight(.semibold))
                Spacer()
            }
            .foregroundColor(.white)
            .padding(.vertical, 10).padding(.horizontal, 12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.1)))
        } else {
            icon.frame(width: 34, height: 34)
        }
    }

    @ViewBuilder private var icon: some View {
        switch e?.state {
        case .done?:
            Image(systemName: "checkmark.circle.fill").font(.title3).foregroundColor(Color.ice)
        case .downloading?:
            ZStack {
                Circle().stroke(Color.white.opacity(0.2), lineWidth: 3)
                Circle().trim(from: 0, to: CGFloat(e?.fraction ?? 0))
                    .stroke(Color.ice, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: "stop.fill").font(.system(size: 8)).foregroundColor(Color.ice)
            }
            .frame(width: 22, height: 22)
        case .queued?:
            Image(systemName: "clock").font(.title3).foregroundColor(.secondary)
        case .failed?:
            Image(systemName: "exclamationmark.circle").font(.title3).foregroundColor(.orange)
        case nil:
            Image(systemName: "arrow.down.circle").font(.title3).foregroundColor(.white.opacity(0.85))
        }
    }

    private var wideText: String {
        let size = item.firstPart?.size.map { " (\(byteString($0)))" } ?? ""
        switch e?.state {
        case .done?: return "Downloaded"
        case .downloading?: return "Downloading \(Int((e?.fraction ?? 0) * 100))%"
        case .queued?: return e?.note ?? "Waiting to download"
        case .failed?: return "Download failed: tap for options"
        case nil: return "Download\(size)"
        }
    }

    private var sheet: ActionSheet {
        let name = item.type == "episode"
            ? "\(item.grandparentTitle ?? "") · \(episodeCode(item)) \(item.title ?? "")"
            : (item.title ?? "this video")
        switch e?.state {
        case nil:
            let size = item.firstPart?.size.map { " (\(byteString($0)))" } ?? ""
            return ActionSheet(title: Text("Download \(name)?"), message: Text("Keeps it on this phone\(size) so it plays with no connection."),
                               buttons: [.default(Text("Download")) { downloads.add(item) }, .cancel()])
        case .done?:
            return ActionSheet(title: Text(name), message: Text("Downloaded to this phone."),
                               buttons: [.destructive(Text("Delete download")) { downloads.remove(item.ratingKey.value) }, .cancel()])
        case .failed?:
            return ActionSheet(title: Text(name), message: Text(e?.note ?? "The download failed."),
                               buttons: [.default(Text("Try again")) { downloads.retry(item.ratingKey.value) },
                                         .destructive(Text("Remove")) { downloads.remove(item.ratingKey.value) }, .cancel()])
        default:
            return ActionSheet(title: Text(name), message: Text(e?.state == .downloading ? "Downloading now." : "Waiting its turn."),
                               buttons: [.destructive(Text("Cancel download")) { downloads.remove(item.ratingKey.value) }, .cancel()])
        }
    }
}

/// "Download season" / "Download all episodes": asks first, then adds them in episode order.
struct DownloadAllButton: View {
    @ObservedObject var downloads = Downloads.shared
    let title: String
    let load: () async -> [PlexItem]
    var show: PlexItem? = nil

    @State private var items: [PlexItem]?
    @State private var asking = false
    @State private var loading = false

    var body: some View {
        Button {
            loading = true
            Task {
                let all = await load().sorted { ($0.parentIndex ?? 0, $0.index ?? 0) < ($1.parentIndex ?? 0, $1.index ?? 0) }
                items = all
                loading = false
                asking = true
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle").font(.title3)
                Text(loading ? "Getting the episodes…" : title).font(.subheadline.weight(.semibold))
                Spacer()
            }
            .foregroundColor(.white)
            .padding(.vertical, 10).padding(.horizontal, 12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.1)))
        }
        .buttonStyle(BorderlessButtonStyle())
        .disabled(loading)
        .actionSheet(isPresented: $asking) {
            let new = (items ?? []).filter { downloads.entry($0.ratingKey.value) == nil }
            let size = new.reduce(Int64(0)) { $0 + ($1.firstPart?.size ?? 0) }
            if new.isEmpty {
                return ActionSheet(title: Text("Already downloading"), message: Text("Every episode is downloaded or in line."), buttons: [.cancel(Text("OK"))])
            }
            return ActionSheet(
                title: Text("\(title)?"),
                message: Text("\(new.count) episode\(new.count == 1 ? "" : "s") (\(byteString(size))), downloaded one at a time in episode order."),
                buttons: [.default(Text("Download \(new.count)")) { downloads.addAll(new, show: show) }, .cancel()])
        }
    }
}

/// Everything downloaded or waiting: the line (in order, drag to reorder), then movies and shows.
struct DownloadsView: View {
    @ObservedObject var downloads = Downloads.shared
    @EnvironmentObject var playback: PlaybackManager
    @EnvironmentObject var app: AppState
    @State private var tab = 0
    @State private var confirmClear = false

    private var waiting: [DownloadEntry] { downloads.entries.filter { $0.state != .done } }
    private var movies: [DownloadEntry] { downloads.entries.filter { $0.state == .done && $0.type != "episode" }.sorted { $0.title < $1.title } }
    private var shows: [(String, [DownloadEntry])] {
        let eps = downloads.entries.filter { $0.state == .done && $0.type == "episode" }
        let groups = Dictionary(grouping: eps) { $0.showTitle ?? "Shows" }
        return groups.keys.sorted().map { k in
            (k, groups[k]!.sorted { ($0.season ?? 0, $0.episode ?? 0) < ($1.season ?? 0, $1.episode ?? 0) })
        }
    }

    var body: some View {
        List {
            Section {
                Picker("", selection: $tab) {
                    Text("Movies").tag(0)
                    Text("Shows").tag(1)
                    Text("In line (\(waiting.count))").tag(2)
                }
                .pickerStyle(SegmentedPickerStyle())
                .listRowBackground(Color.clear)
            }
            if tab == 0 {
                if movies.isEmpty { empty("No movies downloaded yet.") }
                ForEach(movies) { row($0) }.onDelete { idx in idx.map { movies[$0].key }.forEach(downloads.remove) }
            } else if tab == 1 {
                if shows.isEmpty { empty("No episodes downloaded yet.") }
                ForEach(shows, id: \.0) { show, eps in
                    Section(header: Text(show)) {
                        ForEach(eps) { row($0) }.onDelete { idx in idx.map { eps[$0].key }.forEach(downloads.remove) }
                    }
                }
            } else {
                if waiting.isEmpty { empty("Nothing waiting. Tap the download arrow on a movie or episode.") }
                ForEach(waiting) { row($0) }
                    .onDelete { idx in idx.map { waiting[$0].key }.forEach(downloads.remove) }
                    .onMove { downloads.move(waiting: $0, to: $1) }
            }
            Section(footer: Text("\(byteString(downloads.usedBytes)) on this phone. Downloads go one at a time in the order you add them and keep going in the background.")) {
                if !downloads.entries.isEmpty {
                    Button("Delete all downloads") { confirmClear = true }.foregroundColor(.red)
                }
            }
        }
        .listStyle(PlainListStyle())
        .navigationTitle("Downloads")
        .toolbar { if tab == 2 && waiting.count > 1 { EditButton() } }
        .actionSheet(isPresented: $confirmClear) {
            ActionSheet(title: Text("Delete all downloads?"), message: Text("Removes every downloaded video from this phone."),
                        buttons: [.destructive(Text("Delete all")) { downloads.removeAll() }, .cancel()])
        }
    }

    private func empty(_ s: String) -> some View {
        Text(s).foregroundColor(.secondary).listRowBackground(Color.clear)
    }

    private func row(_ e: DownloadEntry) -> some View {
        HStack(spacing: 12) {
            RemoteImage(url: app.client.imageURL(e.thumb ?? e.showThumb, width: 240, height: 136)) {
                Rectangle().fill(Color.white.opacity(0.08))
            }
            .frame(width: 96, height: 54)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 3) {
                if e.type == "episode" {
                    Text("\(e.showTitle ?? "") · S\(e.season ?? 0) E\(e.episode ?? 0)").font(.caption).foregroundColor(Color.ice)
                }
                Text(e.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                Text(status(e)).font(.caption).foregroundColor(.secondary)
                if e.state == .downloading {
                    ProgressView(value: e.fraction).iceTint(Color.ice)
                }
            }
            Spacer()
            if let item = e.asItem() { DownloadButton(item: item) }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard e.state == .done, let item = e.asItem() else { return }
            Task { await playback.play(item) }
        }
    }

    private func status(_ e: DownloadEntry) -> String {
        switch e.state {
        case .done: return byteString(e.size) + (e.viewOffset.map { $0 > 0 ? " · \(runtimeString(max((e.duration ?? 0) - $0, 0))) left" : "" } ?? "")
        case .downloading: return "\(byteString(e.received)) of \(byteString(e.size))"
        case .queued: return e.note ?? "Waiting · \(byteString(e.size))"
        case .failed: return e.note ?? "Failed"
        }
    }
}
