import Foundation
import Network

/// A tiny web server inside the app that sits between the video player and Plex.
///
/// It downloads the file ahead of where you're watching into a cache on the phone's
/// storage, and serves the player from that cache. The player only ever talks to this
/// local server, so when cell signal drops the player just keeps reading what's cached;
/// meanwhile the download retries every few seconds and carries on where it stopped.
///
/// All state lives on one serial queue, so there are no locks.
final class StreamProxy: NSObject, URLSessionDataDelegate {

    struct Snapshot {
        var bufferedBytes: Int64 = 0
        var offline = false
        var bytesPerSecond: Double = 1
        /// The server's last answer when it refused the file (503, 404…); 0 while it sends data.
        var refused: Int = 0
    }

    // MARK: - Configuration

    private let q = DispatchQueue(label: "carplex.proxy")
    private var refusedCode = 0
    private var refusedCount = 0
    private let remote: URL
    /// A finished download: every byte comes from this file and nothing is downloaded.
    private let localFile: URL?
    /// The exact file this proxy loads (its Plex path: part id + file timestamp), to match preloads against.
    var filePath: String { remote.path }
    private let size: Int64
    fileprivate let mime: String
    let bytesPerSecond: Double
    private var aheadLimit: Int64
    private let fullAheadLimit: Int64
    /// Preload mode: only the first `aheadLimit` bytes (and the last few MB) are fetched, and only
    /// while allowed, until `promote()` turns it into the normal cache for the playing video.
    private var preloading = false
    private var hold = false
    private let tailBytes: Int64 = 4 * 1024 * 1024
    /// Preload: byte ranges to fetch in order (start of file or a resume window, then the end of the file).
    private var plan: [(start: Int64, count: Int64)] = []
    private var planIndex = 0
    private var planEnd: Int64 = 0
    private let behindLimit: Int64 = 300 * 1024 * 1024     // keep ~300 MB behind for rewinding
    private let chunkSize: Int64 = 4 * 1024 * 1024
    private let sendSize: Int64 = 512 * 1024
    private let dir: URL
    /// Kept after the player closes (until watched); see VideoStore.
    private let keeps: Bool

    // MARK: - State (only touched on `q`)

    private var listener: NWListener?
    /// Chunk index -> number of bytes stored, always contiguous from the chunk's start.
    private var chunks: [Int64: Int64] = [:]
    private var writeHandle: FileHandle?
    private var writeChunk: Int64 = -1

    private final class Job {
        let conn: NWConnection
        var pos: Int64
        let end: Int64          // exclusive
        var sending = false
        var lastProgress = Date()   // last time bytes went out on this connection
        init(conn: NWConnection, pos: Int64, end: Int64) { self.conn = conn; self.pos = pos; self.end = end }
    }
    private var jobs: [ObjectIdentifier: Job] = [:]
    private var activeJob: ObjectIdentifier?
    /// Where the player is currently reading.
    private var readPos: Int64 = 0

    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var taskStart: Int64 = 0
    /// Last byte the current answer promises (from its Content-Range); nothing past it is stored.
    private var taskEnd: Int64 = .max
    private var downloadPos: Int64 = 0
    private var paused = false          // download held because we're far enough ahead
    private var offline = false
    private var retryPending = false
    private var stopped = false
    private var offlineSince: Date?
    private var lastDataAt = Date()
    /// When video last really came in (lastDataAt also restarts with every new try).
    private var lastByteAt = Date()
    private var lastNetCheck = Date.distantPast
    /// When this proxy started: the first seconds of a video get quicker restarts and a note of each request.
    private var bornAt = Date()
    private var stallTimer: DispatchSourceTimer?
    /// Restarts the download the moment the phone gets a connection back (instead of waiting for a retry).
    private var pathMonitor: NWPathMonitor?

    // MARK: - Setup

    /// - Parameters:
    ///   - aheadSeconds: how much video to keep loaded ahead of the player.
    init(remote: URL, size: Int64, duration: Double, aheadSeconds: Double, container: String?,
         preloadSeconds: Double? = nil, preloadAt: Double = 0, key: String? = nil, localFile: URL? = nil) {
        self.remote = remote
        self.localFile = localFile
        self.size = size
        self.bytesPerSecond = max(Double(size) / max(duration, 1), 50_000)
        switch (container ?? "").lowercased() {
        case "mkv": mime = "video/x-matroska"
        case "mp4", "m4v": mime = "video/mp4"
        case "mov": mime = "video/quicktime"
        case "avi": mime = "video/x-msvideo"
        default: mime = "application/octet-stream"
        }

        // Don't use more storage than is free (leave 2 GB), and never more than 12 GB.
        var wanted = Int64(bytesPerSecond * max(aheadSeconds, 60))
        let free = StreamProxy.freeSpace()
        if free > 0 { wanted = min(wanted, max(free - 2_000_000_000, 200_000_000)) }
        // "Whole video" (aheadSeconds a day or more): up to the video's own size, however big.
        fullAheadLimit = min(wanted, aheadSeconds >= 86_400 ? max(size, 1) : 12_000_000_000)
        if preloadSeconds == nil, aheadSeconds >= 86_400 {
            IceLog.info("Loading the whole video: \(size / 1_000_000) MB\(fullAheadLimit < size ? ", but the phone's storage only allows \(fullAheadLimit / 1_000_000) MB ahead" : "")")
        }
        aheadLimit = fullAheadLimit
        if let pre = preloadSeconds {
            preloading = true
            hold = true
            let want = min(max(Int64(bytesPerSecond * pre * 1.1), 4_000_000), 80_000_000)
            var p: [(start: Int64, count: Int64)] = []
            if preloadAt > 1, duration > 0 {
                // Resuming partway: the file's start (headers), then a window around the resume point
                // (estimated from the average bitrate, so start a little before it).
                p.append((0, 2_000_000))
                let before = Int64(bytesPerSecond * 10)
                let est = Int64(Double(size) * preloadAt / duration)
                p.append((max(est - before, 0), want + before))
            } else {
                p.append((0, want))
            }
            p.append((size - tailBytes, tailBytes))
            plan = p.filter { $0.start >= 0 && $0.start < size }.map { ($0.start, min($0.count, size - $0.start)) }
        }

        if localFile == nil, let key, let kept = VideoStore.claim(key: key, size: size, file: remote.path) {
            dir = kept
            keeps = true
        } else {
            dir = StreamProxy.cacheRoot.appendingPathComponent("stream-" + UUID().uuidString, isDirectory: true)
            keeps = false
        }
        super.init()
        if keeps {
            // Whatever was downloaded last time is already here.
            chunks = VideoStore.savedChunks(in: dir).filter { $0.value <= chunkLength($0.key) }
            if !chunks.isEmpty {
                IceLog.info("Saved video: \(chunks.values.reduce(0, +) / 1_000_000) MB already on the phone for \(key ?? "")")
            }
        }
    }

    static var cacheRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    /// Deletes caches left behind if the app was killed mid-video.
    static func cleanUpOldCaches() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil) else { return }
        for url in items where url.lastPathComponent.hasPrefix("stream-") {
            try? fm.removeItem(at: url)
        }
    }

    private static func freeSpace() -> Int64 {
        let values = try? cacheRoot.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    /// Starts the local server and returns the address to give the player.
    func start() async throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        session = makeSession()

        let url = try await listen()
        let mon = NWPathMonitor()
        mon.pathUpdateHandler = { [weak self] path in
            // Runs on q.
            guard let self, !self.stopped else { return }
            if path.status != .satisfied {
                // Lost it: drop the download now (it would otherwise hang until it times out) so it
                // restarts the moment the connection is back.
                if !self.offline {
                    self.offlineSince = Date()
                    IceLog.info("proxy: phone has no connection")
                }
                self.offline = true
                if self.task != nil && !self.paused { self.task?.cancel(); self.task = nil }
                return
            }
            // A download started (or got data) in the last 8 s is still connecting or working: leave it.
            // Restarting it on every change while the phone brings its connections back up (cellular,
            // VPN…) kept cutting off the attempt that would have worked.
            let fresh = self.task != nil && Date().timeIntervalSince(self.lastDataAt) < 8
            let quiet = self.task != nil && !self.paused && !fresh
            guard (self.offline || self.retryPending || quiet), !fresh else { return }
            let kinds = path.availableInterfaces.map { i -> String in
                switch i.type {
                case .cellular: return "cellular"
                case .wifi: return "wifi"
                case .wiredEthernet: return "wired"
                case .loopback: return "loopback"
                default: return i.name
                }
            }
            IceLog.info("proxy: connection is back (\(kinds.joined(separator: ", "))); loading again")
            self.task?.cancel()
            self.task = nil
            self.freshSession("network changed")
            self.retryPending = false
            self.resumeDownload()
        }
        mon.start(queue: q)
        pathMonitor = mon
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            // Safety net: download stopped because it was far enough ahead, and the player has since used it
            // up past 90% of the limit: start it again (whichever connection is reading).
            if self.task == nil, !self.retryPending, !self.preloading, !self.offline {
                if let a = self.activeJob, let j = self.jobs[a] { self.readPos = j.pos }
                if self.readPos < self.size, self.available(from: self.readPos) < self.aheadLimit * 9 / 10 {
                    self.runDownload(from: self.readPos)
                    return
                }
            }
            guard let task = self.task, !self.paused, !self.preloading else { return }
            // Still getting data, but slowly: a long download over cellular can slow to a trickle
            // (1 Mbps, then 0.3) while a fresh connection gets full speed. Over 20 s at under half the
            // video's rate while short of the load-ahead target: reconnect (at most every 30 s).
            let span = Date().timeIntervalSince(self.winStart)
            if span >= 20, Date().timeIntervalSince(self.lastSlowRestart) >= 30,
               self.downloadPos - self.readPos < self.aheadLimit * 9 / 10 {
                let rate = Double(self.winBytes) / span
                if rate < self.bytesPerSecond / 2 {
                    IceLog.info(String(format: "proxy: loading slowly (%.1f Mbps, video needs %.1f); trying a fresh connection alongside",
                                       rate * 8 / 1_000_000, self.bytesPerSecond * 8 / 1_000_000))
                    self.lastSlowRestart = Date()
                    self.probeFreshConnection(currentRate: rate)
                    return
                }
            }
            // In the first 30 s (a video starting, e.g. the next episode while casting) a dead download is
            // restarted after 4 s instead of 10: Dec 15 the phone sat 17 s on one while the screen waited.
            let young = Date().timeIntervalSince(self.bornAt) < 30
            let limit: TimeInterval = young ? 4 : 10
            guard Date().timeIntervalSince(self.lastDataAt) > limit else { return }
            IceLog.info("proxy: download got nothing for \(Int(limit)) s; starting it again")
            task.cancel()
            self.task = nil
            self.freshSession("nothing came back")
            if !self.offline { self.offlineSince = Date() }
            self.offline = true
            self.scheduleRetry()
        }
        t.resume()
        stallTimer = t
        // Start filling the cache right away (a preload waits until it's allowed).
        q.async { if !self.hold { self.runDownload(from: 0) } }
        return url
    }

    /// Whether the local server is still up. iOS can shut it down while the app sits in the background
    /// (e.g. paused with the phone locked); the player then can't read anything until it's restarted.
    private(set) var listening = false
    private var currentURL: URL?

    /// The address to give the player, restarting the local server first if iOS shut it down. The cache is kept.
    /// `force`: restart it even if it says it's up. After the app was asleep it can look fine and never answer
    /// (Dec 26: a video preloaded 22 min before Play loaded on and on, but the player never got any of it).
    func ensureListening(force: Bool = false) async -> URL? {
        if !force, listening, let u = currentURL { return u }
        if stopped { return nil }
        IceLog.info(listening ? "proxy: restarting the local server to be sure it answers" : "proxy: local server was shut down; restarting it")
        q.sync {
            listening = false
            listener?.cancel()
            listener = nil
            for job in jobs.values { job.conn.cancel() }
            jobs.removeAll()
            activeJob = nil
        }
        return try? await listen()
    }

    private func listen() async throws -> URL {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: .any)
        listener = l
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }

        final class Once { var done = false }
        let once = Once()
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            l.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.listening = true
                    if !once.done { once.done = true; cont.resume(returning: l.port?.rawValue ?? 0) }
                case .failed(let err):
                    if self?.listener === l { self?.listening = false }
                    IceLog.info("proxy: local server failed: \(err)")
                    if !once.done { once.done = true; cont.resume(throwing: err) }
                case .cancelled:
                    if self?.listener === l { self?.listening = false }
                default:
                    break
                }
            }
            l.start(queue: q)
        }
        guard port != 0, let url = URL(string: "http://127.0.0.1:\(port)/media") else {
            throw URLError(.cannotConnectToHost)
        }
        currentURL = url
        return url
    }

    /// Stops everything and deletes the cache. Safe to call from any thread.
    func stop() {
        q.sync {
            stopped = true
            task?.cancel()
            task = nil
            pathMonitor?.cancel()
            pathMonitor = nil
            stallTimer?.cancel()
            stallTimer = nil
            session?.invalidateAndCancel()
            session = nil
            listener?.cancel()
            listener = nil
            for job in jobs.values { job.conn.cancel() }
            jobs.removeAll()
            try? writeHandle?.close()
            writeHandle = nil
        }
        if keeps { VideoStore.release(dir) } else { try? FileManager.default.removeItem(at: dir) }
    }

    /// Preload only: let it download (true) or hold it so the playing video gets the bandwidth (false).
    func setAllowed(_ on: Bool) {
        q.async {
            guard self.preloading, !self.stopped, self.hold == on else { return }
            self.hold = !on
            if on {
                if let t = self.task, self.paused { t.resume(); self.paused = false }
                else if self.task == nil { self.nextPlanStep() }
            } else if let t = self.task, !self.paused {
                t.suspend()
                self.paused = true
            }
        }
    }

    /// Last minutes of the video: keep downloading all the way to the end, whatever the buffer setting.
    func loadToEnd() {
        q.async {
            guard !self.preloading, !self.stopped, self.aheadLimit < self.size else { return }
            IceLog.info("Last minutes: loading to the end of the video")
            self.aheadLimit = self.size
            if let t = self.task, self.paused { t.resume(); self.paused = false }
            else if self.task == nil, !self.retryPending { self.runDownload(from: self.readPos) }
        }
    }

    /// The preloaded video is now playing: become its normal cache.
    func promote() {
        q.async {
            guard self.preloading else { return }
            self.preloading = false
            self.hold = false
            // It starts now: quick restarts and the note of each request count from here. Connections to the
            // server from a while ago are probably dead.
            let idle = Date().timeIntervalSince(self.lastDataAt)
            self.bornAt = Date()
            if idle > 60 { self.freshSession("preloaded \(Int(idle)) s ago") }
            self.aheadLimit = self.fullAheadLimit
            // Stop any preload download; the player's reads decide what downloads next.
            self.task?.cancel()
            self.task = nil
            self.paused = false
        }
    }

    /// Preload: start the next range that isn't downloaded yet.
    private func nextPlanStep() {
        while planIndex < plan.count {
            let (a, n) = plan[planIndex]
            if available(from: a) >= n { planIndex += 1; continue }
            planEnd = a + n
            runDownload(from: a)
            return
        }
    }

    /// Casting: when on, the screen is told the MKV's subtitle tracks aren't subtitles, so it can't turn
    /// one on by itself. Only the one byte that says "subtitle" in each track's header changes, and only
    /// in what's sent; the saved file is untouched.
    func setHideSubtitles(_ on: Bool) { q.async { self.hideSubtitles = on } }
    /// Casting: show the screen only the English sound when the file also has other languages (the screen plays
    /// whichever track the file marks as default, and Ice can't pick a track for it).
    func setEnglishAudioOnly(_ on: Bool) { q.async { self.englishAudioOnly = on } }

    /// Seconds of video on the phone starting at `seconds` into it (by the average bitrate).
    func secondsLoaded(at seconds: Double, duration: Double) -> Double {
        q.sync {
            guard duration > 0 else { return 0 }
            let pos = Int64(Double(size) * min(max(seconds / duration, 0), 1))
            return Double(available(from: pos)) / bytesPerSecond
        }
    }

    func snapshot() -> Snapshot {
        q.sync {
            Snapshot(bufferedBytes: available(from: readPos), offline: offline, bytesPerSecond: bytesPerSecond,
                     refused: refusedCode)
        }
    }

    // MARK: - Cache bookkeeping

    private func chunkURL(_ i: Int64) -> URL { dir.appendingPathComponent("\(i).bin") }

    private func chunkLength(_ i: Int64) -> Int64 { min(chunkSize, size - i * chunkSize) }

    /// Number of cached bytes available in a row starting at `pos`.
    fileprivate func available(from pos: Int64) -> Int64 {
        if localFile != nil { return max(size - pos, 0) }
        var p = pos
        var total: Int64 = 0
        while p < size {
            let ci = p / chunkSize
            let have = chunks[ci] ?? 0
            let within = p - ci * chunkSize
            if have <= within { break }
            let n = have - within
            total += n
            p += n
            if have < chunkLength(ci) { break }
        }
        return total
    }

    /// First byte at or before the end of the cached run that starts at `pos`, where a download should begin.
    private func firstMissing(from pos: Int64) -> Int64 {
        if localFile != nil { return size }
        var ci = max(pos, 0) / chunkSize
        while ci * chunkSize < size, (chunks[ci] ?? 0) >= chunkLength(ci) { ci += 1 }
        return min(ci * chunkSize + (chunks[ci] ?? 0), size)
    }

    fileprivate func readCached(at pos: Int64, max n: Int64) -> Data? {
        if let localFile {
            let count = min(n, size - pos)
            guard count > 0, let h = try? FileHandle(forReadingFrom: localFile) else { return nil }
            defer { try? h.close() }
            do {
                try h.seek(toOffset: UInt64(pos))
                return try h.read(upToCount: Int(count))
            } catch {
                return nil
            }
        }
        let ci = pos / chunkSize
        let have = chunks[ci] ?? 0
        let within = pos - ci * chunkSize
        let count = min(n, have - within)
        guard count > 0, let h = try? FileHandle(forReadingFrom: chunkURL(ci)) else { return nil }
        defer { try? h.close() }
        do {
            try h.seek(toOffset: UInt64(within))
            return try h.read(upToCount: Int(count))
        } catch {
            return nil
        }
    }

    /// Writes downloaded bytes that start at `offset` (always the contiguous end of a chunk).
    private func store(_ data: Data, at offset: Int64) {
        var off = offset
        var idx = 0
        while idx < data.count {
            let ci = off / chunkSize
            let within = off - ci * chunkSize
            let n = Int(min(Int64(data.count - idx), chunkSize - within))
            let have = chunks[ci] ?? 0
            if within + Int64(n) > have {
                // Skip any part we already have, append the rest.
                let skip = Int(max(have - within, 0))
                if within <= have {
                    if append(data.subdata(in: (idx + skip)..<(idx + n)), toChunk: ci) {
                        chunks[ci] = within + Int64(n)      // only once it's really on disk
                    } else {
                        // Couldn't write (phone full, disk error): forget this piece entirely so nothing ever
                        // reads bytes that aren't there; it's downloaded again when needed.
                        chunks[ci] = nil
                        if writeChunk == ci { try? writeHandle?.close(); writeHandle = nil; writeChunk = -1 }
                        try? FileManager.default.removeItem(at: chunkURL(ci))
                        writeFailures += 1
                        if !loggedWriteFail {
                            loggedWriteFail = true
                            IceLog.info("proxy: couldn't save to the phone (full or a disk error)")
                        }
                        if writeFailures >= 3 {
                            failLock.lock(); _storageFailed = true; failLock.unlock()
                        }
                    }
                }
            }
            off += Int64(n)
            idx += n
        }
    }

    private var loggedWriteFail = false
    private var writeFailures = 0
    private let failLock = NSLock()
    private var _storageFailed = false
    /// The phone keeps refusing to save (full or a disk error). This relay only plays from what it saves,
    /// so the player switches to streaming straight from Plex (PlaybackManager watches this).
    var storageFailed: Bool {
        failLock.lock(); defer { failLock.unlock() }
        return _storageFailed
    }

    /// True only if every byte was written.
    private func append(_ data: Data, toChunk ci: Int64) -> Bool {
        if writeChunk != ci || writeHandle == nil {
            try? writeHandle?.close()
            let url = chunkURL(ci)
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            writeHandle = try? FileHandle(forWritingTo: url)
            writeChunk = ci
        }
        guard let h = writeHandle else { return false }
        do {
            _ = try h.seekToEnd()
            try h.write(contentsOf: data)
            return true
        } catch {
            try? h.close()
            writeHandle = nil
            return false
        }
    }

    /// Frees storage once the cache is over budget, dropping chunks farthest from the
    /// player first (behind counts double). Chunks around the player are never dropped,
    /// so VLC peeking at the end of an MKV file doesn't wipe out the start.
    private func trim() {
        // Keeping downloads: only trim inside this video if it alone would go over the overall limit.
        let budget = keeps ? max(aheadLimit + behindLimit, VideoStore.limitBytes) : aheadLimit + behindLimit
        var total = chunks.values.reduce(0, +)
        guard total > budget else { return }
        let protectLow = readPos - 64 * 1024 * 1024
        let protectHigh = readPos + aheadLimit
        func distance(_ ci: Int64) -> Int64 {
            let s = ci * chunkSize
            return s < readPos ? (readPos - s) * 2 : s - readPos
        }
        for ci in chunks.keys.sorted(by: { distance($0) > distance($1) }) {
            guard total > budget else { break }
            let s = ci * chunkSize
            if s + chunkSize > protectLow && s < protectHigh { continue }
            total -= chunks[ci] ?? 0
            chunks[ci] = nil
            if ci == writeChunk { try? writeHandle?.close(); writeHandle = nil; writeChunk = -1 }
            try? FileManager.default.removeItem(at: chunkURL(ci))
        }
    }

    // MARK: - Downloading from Plex

    private func runDownload(from pos: Int64) {
        if Date().timeIntervalSince(bornAt) < 60 {
            IceLog.info(String(format: "proxy: asking the server from byte %lld (%.1f s after start)", pos, Date().timeIntervalSince(bornAt)))
        }
        guard !stopped, let session else { return }
        task?.cancel()
        task = nil
        paused = false
        let start = firstMissing(from: pos)
        guard start < size else { return }

        var req = URLRequest(url: remote)
        req.setValue("bytes=\(start)-", forHTTPHeaderField: "Range")
        req.timeoutInterval = 20
        taskStart = start
        taskEnd = .max
        downloadPos = start
        let t = session.dataTask(with: req)
        task = t
        lastDataAt = Date()
        winBytes = 0
        winStart = Date()
        if Date().timeIntervalSince(speedSince) > 90 { speedBytes = 0; speedSince = Date() }
        t.resume()
    }

    /// Makes sure something is downloading toward `pos`.
    private func ensureDownloading(toward pos: Int64) {
        if retryPending { return }  // a retry is already scheduled and will start from the player's spot
        if let _ = task, taskStart <= pos, pos <= downloadPos + chunkSize * 2 {
            if paused { task?.resume(); paused = false }
            return
        }
        runDownload(from: pos)
    }

    private func scheduleRetry() {
        guard !stopped, !retryPending else { return }
        // Nothing for a while: note in the log whether it's the signal, or WireGuard / the server.
        if refusedCode == 0, Date().timeIntervalSince(lastByteAt) > 15, Date().timeIntervalSince(lastNetCheck) > 60 {
            lastNetCheck = Date()
            let types = pathMonitor?.currentPath.availableInterfaces.map(\.type) ?? []
            NetCheck.run(server: remote, interfaces: [.cellular, .wifi].filter { types.contains($0) })
        }
        retryPending = true
        q.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, !self.stopped else { return }
            self.retryPending = false
            self.resumeDownload()
        }
    }

    /// Start downloading again — from where a reader is waiting, if one is (a cast screen can have several
    /// connections open, and the last one opened isn't always the one playing).
    private func resumeDownload() {
        guard !stopped else { return }
        if preloading { if !hold { nextPlanStep() }; return }
        if let waiting = jobs.values.filter({ !$0.sending && $0.pos < $0.end && available(from: $0.pos) <= 0 })
            .min(by: { $0.pos < $1.pos }) {
            activeJob = ObjectIdentifier(waiting.conn)
            readPos = waiting.pos
        }
        runDownload(from: readPos)
    }

    private func throttle() {
        guard let t = task else { return }
        if preloading {
            if hold {
                if !paused { t.suspend(); paused = true }
                return
            }
            // This range done: move on to the next (ends with the end of the file, where some formats keep their index).
            if downloadPos >= planEnd {
                t.cancel()
                task = nil
                planIndex += 1
                nextPlanStep()
            }
            return
        }
        let ahead = downloadPos - readPos
        if ahead > aheadLimit {
            // Far enough ahead: stop the download outright. (Pausing the request isn't enough: over some
            // connections iOS keeps pulling data in anyway, which let it run 30+ minutes past the setting.)
            // It starts again from the first missing byte once the player gets within 90% of the limit.
            t.cancel()
            task = nil
            paused = false
            if !loggedPause {
                loggedPause = true
                IceLog.info("Download paused: \(ahead / 1_000_000) MB loaded ahead (setting allows \(aheadLimit / 1_000_000) MB)")
            }
        }
    }
    private var loggedPause = false
    private var speedBytes: Int64 = 0
    private var winBytes: Int64 = 0      // bytes on the current connection, for the slow-connection check
    private var winStart = Date()
    private var lastSlowRestart = Date.distantPast
    private var probing = false

    private static func config(timeout: TimeInterval) -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return cfg
    }

    private func makeSession() -> URLSession {
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 1
        opQueue.underlyingQueue = q
        return URLSession(configuration: Self.config(timeout: 20), delegate: self, delegateQueue: opQueue)
    }

    /// Throws away every open connection and starts a new set. A connection pool kept across a network change
    /// can keep handing out a connection that's dead inside the VPN tunnel (no error, just no data), so every
    /// retry got nothing until the VPN was switched off and on. New connections go through the tunnel as it is now.
    private func freshSession(_ why: String) {
        guard !stopped else { return }
        let old = session
        session = makeSession()
        old?.invalidateAndCancel()
        IceLog.info("proxy: new connections (\(why))")
    }

    /// The download is crawling: try a brand-new connection on the side first (512 KB). Only if it is clearly
    /// faster does the download move over; otherwise the slow one keeps going (a slow connection beats none).
    private func probeFreshConnection(currentRate: Double) {
        guard !probing, !stopped, downloadPos < size else { return }
        probing = true
        let ps = URLSession(configuration: Self.config(timeout: 8))
        var req = URLRequest(url: remote)
        let a = downloadPos, b = min(size - 1, downloadPos + 524_287)
        req.setValue("bytes=\(a)-\(b)", forHTTPHeaderField: "Range")
        let t0 = Date()
        ps.dataTask(with: req) { [weak self] data, _, err in
            ps.finishTasksAndInvalidate()
            guard let self else { return }
            self.q.async {
                self.probing = false
                guard !self.stopped else { return }
                let got = Double(data?.count ?? 0)
                let rate = got / max(Date().timeIntervalSince(t0), 0.05)
                if err == nil, got >= Double(b - a + 1) / 2, rate > currentRate * 1.5 {
                    IceLog.info(String(format: "proxy: a fresh connection is faster (%.1f vs %.1f Mbps); switching",
                                       rate * 8 / 1_000_000, currentRate * 8 / 1_000_000))
                    self.freshSession("faster connection found")
                    self.task?.cancel()
                    self.task = nil
                    self.runDownload(from: self.readPos)
                } else {
                    IceLog.info("proxy: a fresh connection wasn't faster; keeping the slow one going")
                }
            }
        }.resume()
    }
    /// Casting: hide the file's subtitle tracks from the screen (MKV only; see trackTypeOffsets).
    private var hideSubtitles = false
    private var englishAudioOnly = false
    var loggedHiddenCount = -1
    var loggedAudioCount = -1
    private var speedSince = Date()

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard dataTask === task else { completionHandler(.cancel); return }
        let http = response as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        let fullLength = http?.expectedContentLength ?? -1
        let fullLengthOK = fullLength == size
        // 206 = partial content as asked, but only if its Content-Range says exactly where it starts (and the
        // file is the size we expect): data written at the wrong place would end up in the saved video.
        // 200 is only OK if we asked from the very beginning.
        if code == 206, let r = Self.contentRange(http?.value(forHTTPHeaderField: "Content-Range")),
           r.start == taskStart, r.end >= r.start, r.total == size, r.end < size {
            taskEnd = r.end
            completionHandler(.allow)
        } else if code == 200 && taskStart == 0 && fullLengthOK {
            taskEnd = size - 1
            completionHandler(.allow)
        } else {
            if code == 206 {
                IceLog.info("proxy: server sent the wrong part (\(http?.value(forHTTPHeaderField: "Content-Range") ?? "no Content-Range") for byte \(taskStart)); asking again")
            } else {
                // Refused (503: Plex prefers another version; 404: file gone…). Logged when it changes and then
                // every 20th time, so it's never invisible but doesn't flood the log.
                refusedCount += 1
                if code != refusedCode || refusedCount % 20 == 0 {
                    IceLog.info("proxy: server answered \(code) instead of the video (byte \(taskStart), \(refusedCount)× so far); asking again")
                }
                refusedCode = code
            }
            completionHandler(.cancel)
            task = nil
            scheduleRetry()
        }
    }

    /// "bytes a-b/total" → (a, b, total); total is nil for "*".
    static func contentRange(_ header: String?) -> (start: Int64, end: Int64, total: Int64?)? {
        guard let h = header?.trimmingCharacters(in: .whitespaces), h.lowercased().hasPrefix("bytes ") else { return nil }
        let rest = h.dropFirst(6)
        let parts = rest.split(separator: "/", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        let range = parts[0].split(separator: "-", maxSplits: 1)
        guard range.count == 2, let a = Int64(range[0]), let b = Int64(range[1]) else { return nil }
        let total: Int64? = parts[1] == "*" ? nil : Int64(parts[1])
        if parts[1] != "*" && total == nil { return nil }
        return (a, b, total)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive incoming: Data) {
        guard dataTask === task, !stopped else { return }
        var data = incoming
        let room = taskEnd - downloadPos + 1
        var reachedEnd = false
        if room <= 0 {
            data = Data()
            reachedEnd = true
        } else if Int64(data.count) >= room {
            data = data.prefix(Int(room))          // never past what this answer promised
            reachedEnd = true
        }
        if refusedCode != 0 {
            IceLog.info("proxy: server is sending the video again (after \(refusedCount) refusals)")
            refusedCode = 0
            refusedCount = 0
        }
        lastByteAt = Date()
        store(data, at: downloadPos)
        downloadPos += Int64(data.count)
        if reachedEnd && downloadPos < size {
            // The server sent a shorter part than asked (allowed) or more than it promised: carry on from the
            // first missing byte with a new request.
            task?.cancel()
            task = nil
            q.async { [weak self] in self?.resumeDownload() }
        }
        lastDataAt = Date()
        speedBytes += Int64(data.count)
        winBytes += Int64(data.count)
        let span = Date().timeIntervalSince(speedSince)
        if span >= 60 {
            // Once a minute while loading: is the connection keeping up with the video?
            let got = Double(speedBytes) * 8 / span / 1_000_000
            let need = bytesPerSecond * 8 / 1_000_000
            let ahead = Double(available(from: readPos)) / bytesPerSecond
            IceLog.info(String(format: "proxy: loading at %.1f Mbps, this video plays at %.1f Mbps, %d s loaded ahead%@",
                               got, need, Int(ahead), got < need ? " (slower than the video: loaded amount will shrink)" : ""))
            speedBytes = 0
            speedSince = Date()
        }
        if offline, let since = offlineSince {
            IceLog.info("proxy: loading again after \(Int(Date().timeIntervalSince(since))) s without a connection")
            offlineSince = nil
        }
        offline = false
        pumpAll()
        throttle()
    }

    func urlSession(_ session: URLSession, task finished: URLSessionTask, didCompleteWithError error: Error?) {
        guard finished === task, !stopped else { return }
        task = nil
        if let err = error as? URLError, err.code == .cancelled { return }
        if paused {
            // The server gave up on our held connection. Not a signal problem; resume later.
            paused = false
            return
        }
        if error != nil {
            if !offline {
                offlineSince = Date()
                IceLog.info("proxy: lost the connection while loading (\((error as NSError?)?.localizedDescription ?? "")); retrying every 3 s")
            }
            offline = true
            scheduleRetry()
        } else if downloadPos < size {
            // Server ended early; keep going.
            scheduleRetry()
        }
    }

    // MARK: - Serving the player

    private func accept(_ conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.removeJob(ObjectIdentifier(conn))
            default:
                break
            }
        }
        conn.start(queue: q)
        receiveHeader(conn, buffer: Data())
    }

    private func receiveHeader(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                self.handleRequest(conn, header: String(decoding: buf[buf.startIndex..<r.lowerBound], as: UTF8.self))
            } else if err != nil || done || buf.count > 64 * 1024 {
                conn.cancel()
            } else {
                self.receiveHeader(conn, buffer: buf)
            }
        }
    }

    private func handleRequest(_ conn: NWConnection, header: String) {
        let lines = header.components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ") ?? []
        let method = first.first.map(String.init) ?? "GET"
        // Only the video's own address gets the video. Anything else (e.g. Cast looking for a
        // description page on this phone's ports) gets a quick "not here" instead of the whole file.
        let path = first.count > 1 ? String(first[1].split(separator: "?").first ?? "") : ""
        guard path == "/media" else {
            let resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        var start: Int64 = 0
        var end: Int64 = size - 1
        var partial = false
        for line in lines where line.lowercased().hasPrefix("range:") {
            // "Range: bytes=START-END" (END optional)
            if let eq = line.firstIndex(of: "=") {
                let spec = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
                if let s = parts.first, let v = Int64(s.trimmingCharacters(in: .whitespaces)) {
                    start = v
                    partial = true
                }
                if parts.count > 1, let e = Int64(parts[1].trimmingCharacters(in: .whitespaces)) {
                    end = min(e, size - 1)
                }
            }
        }

        if start >= size || start > end {
            let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        var resp = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        resp += "Content-Type: \(mime)\r\n"
        resp += "Accept-Ranges: bytes\r\n"
        resp += "Content-Length: \(end - start + 1)\r\n"
        if partial { resp += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
        resp += "Connection: close\r\n\r\n"

        if method == "HEAD" {
            conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        let job = Job(conn: conn, pos: start, end: end + 1)
        let id = ObjectIdentifier(conn)
        jobs[id] = job
        activeJob = id
        readPos = start
        job.sending = true
        conn.send(content: Data(resp.utf8), completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            job.sending = false
            if err != nil { conn.cancel(); self.removeJob(id); return }
            self.pump(job)
        })
        ensureDownloading(toward: start)
    }

    /// Forget a finished/closed connection. If it was the one the player was reading from,
    /// hand that role to another open connection so downloads keep following the player.
    private func removeJob(_ id: ObjectIdentifier) {
        jobs[id] = nil
        if activeJob == id {
            activeJob = jobs.values.max(by: { $0.pos < $1.pos }).map { ObjectIdentifier($0.conn) }
            if let a = activeJob, let j = jobs[a] {
                readPos = j.pos
                pump(j)  // resumes it, or points the download back at it if it needs data
            }
        }
    }

    private func pumpAll() {
        for job in jobs.values where !job.sending { pump(job) }
    }

    private func pump(_ job: Job) {
        let id = ObjectIdentifier(job.conn)
        guard !job.sending, jobs[id] != nil, !stopped else { return }

        if job.pos >= job.end {
            removeJob(id)
            job.conn.send(content: nil, contentContext: .finalMessage, isComplete: true,
                          completion: .contentProcessed { _ in job.conn.cancel() })
            return
        }

        let avail = available(from: job.pos)
        if avail <= 0 {
            // Not downloaded yet: the player waits here (it shows as buffering) instead of failing.
            if id == activeJob { ensureDownloading(toward: job.pos) }
            else if task == nil && !retryPending {
                activeJob = id
                readPos = job.pos
                ensureDownloading(toward: job.pos)
            }
            return
        }

        let n = min(avail, sendSize, job.end - job.pos)
        guard var data = readCached(at: job.pos, max: n), !data.isEmpty else { return }
        if (hideSubtitles || englishAudioOnly), job.pos < headerScan {
            patchHeader(&data, at: job.pos, subtitles: hideSubtitles, audio: englishAudioOnly)
        }
        job.sending = true
        job.conn.send(content: data, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            job.sending = false
            if err != nil {
                job.conn.cancel()
                self.removeJob(id)
                return
            }
            job.pos += Int64(data.count)
            job.lastProgress = Date()
            // The TV may open a new connection and simply stop reading the old one (which stays open). The
            // download only follows the "active" connection, so it would never restart and the video ran dry
            // (Dec 2: paused after ~5 min loaded ahead). A connection that's moving takes over from one that's
            // gone quiet.
            if id != self.activeJob {
                let cur = self.activeJob.flatMap { self.jobs[$0] }
                if cur == nil || Date().timeIntervalSince(cur!.lastProgress) > 5 {
                    self.activeJob = id
                }
            }
            if id == self.activeJob {
                self.readPos = job.pos
                self.trim()
                self.throttle()
                if self.task == nil && !self.retryPending && self.available(from: self.readPos) < self.aheadLimit * 9 / 10 {
                    self.runDownload(from: self.readPos)
                }
            }
            self.pump(job)
        })
    }
}


// MARK: - Hiding MKV subtitle tracks (casting)

private let headerScan: Int64 = 4_000_000

extension StreamProxy {
    /// For bytes being sent at `pos`: changes TrackType "subtitle" (0x11) and/or non-English "audio" (0x02) to
    /// "control" (0x20), so the screen doesn't see those tracks. Same length, so nothing else in the file moves.
    func patchHeader(_ data: inout Data, at pos: Int64, subtitles: Bool, audio: Bool) {
        guard mime == "video/x-matroska" else { return }
        let have = min(availableFromStart(), headerScan)
        guard have > 0, let head = readRange(0, have) else { return }
        let found = StreamProxy.trackTypeOffsets(head)
        var offs: [(Int64, UInt8)] = []
        if subtitles {
            offs += found.subtitles.map { ($0, UInt8(0x11)) }
            if found.subtitles.count != loggedHiddenCount {
                loggedHiddenCount = found.subtitles.count
                IceLog.info("Cast: hiding \(found.subtitles.count) subtitle track(s) from the screen")
            }
        }
        if audio {
            offs += found.foreignAudio.map { ($0, UInt8(0x02)) }
            if found.foreignAudio.count != loggedAudioCount {
                loggedAudioCount = found.foreignAudio.count
                if !found.foreignAudio.isEmpty {
                    IceLog.info("Cast: hiding \(found.foreignAudio.count) non-English sound track(s) from the screen (sound tracks: \(found.audioLanguages.joined(separator: ", ")))")
                }
            }
        }
        let base = data.startIndex
        for (o, was) in offs where o >= pos && o < pos + Int64(data.count) {
            let i = base + Int(o - pos)
            if data[i] == was { data[i] = 0x20 }
        }
    }
}

extension StreamProxy {
    fileprivate func availableFromStart() -> Int64 { available(from: 0) }

    /// Bytes [start, start+count) from the cache (they must all be there).
    fileprivate func readRange(_ start: Int64, _ count: Int64) -> Data? {
        var out = Data(capacity: Int(count))
        var pos = start
        while pos < start + count {
            guard let d = readCached(at: pos, max: start + count - pos), !d.isEmpty else { return nil }
            out.append(d)
            pos += Int64(d.count)
        }
        return out
    }

    struct TrackTypes {
        var subtitles: [Int64] = []
        /// Non-English sound tracks, only when the file also has an English one (otherwise nothing is hidden).
        var foreignAudio: [Int64] = []
        var audioLanguages: [String] = []
    }

    /// Offsets of the TrackType byte of every subtitle track, and of every non-English sound track when there's
    /// also an English one, in an MKV header (as far as `d` reaches). A track with no language is English (the
    /// Matroska default) or unknown, and is never hidden.
    static func trackTypeOffsets(_ d: Data) -> TrackTypes {
        let b = [UInt8](d)
        let n = b.count

        // EBML variable-length number at i: (value, length). ID keeps its marker bits.
        func vint(_ i: Int, keepMarker: Bool) -> (UInt64, Int)? {
            guard i < n, b[i] != 0 else { return nil }
            var len = 1
            var mask: UInt8 = 0x80
            while b[i] & mask == 0 { len += 1; mask >>= 1 }
            guard len <= 8, i + len <= n else { return nil }
            var v = UInt64(keepMarker ? b[i] : b[i] & (mask - 1))
            for k in 1..<len { v = (v << 8) | UInt64(b[i + k]) }
            return (v, len)
        }
        // Element header at i: (id, size, dataStart); size nil = unknown.
        func element(_ i: Int) -> (UInt64, UInt64?, Int)? {
            guard let (id, il) = vint(i, keepMarker: true),
                  let (sz, sl) = vint(i + il, keepMarker: false) else { return nil }
            let allOnes = sl == 8 ? UInt64.max >> 8 : (UInt64(1) << UInt64(7 * sl)) - 1
            return (id, sz == allOnes ? nil : sz, i + il + sl)
        }

        var out = TrackTypes()
        var audio: [(Int64, String)] = []
        guard let (ebml, ebmlSize, ebmlData) = element(0), ebml == 0x1A45DFA3, let es = ebmlSize else { return out }
        var i = ebmlData + Int(es)
        guard let (seg, segSize, segData) = element(i), seg == 0x18538067 else { return out }
        let segEnd = segSize.map { min(segData + Int($0), n) } ?? n
        i = segData
        while i < segEnd, let (id, size, data) = element(i) {
            if id == 0x1F43B675 { break }                 // first Cluster: past the header
            guard let sz = size else { break }
            let end = data + Int(sz)
            if id == 0x1654AE6B {                         // Tracks
                var t = data
                while t < min(end, n), let (tid, tsz, tdata) = element(t), let ts = tsz {
                    let tend = tdata + Int(ts)
                    if tid == 0xAE {                      // TrackEntry
                        var e = tdata
                        var typeAt = -1, type: UInt8 = 0, lang = "", bcp = ""
                        while e < min(tend, n), let (eid, esz, edata) = element(e), let ez = esz {
                            if eid == 0x83, ez == 1, edata < n { typeAt = edata; type = b[edata] }
                            if eid == 0x22B59C || eid == 0x22B59D, edata + Int(ez) <= n {      // Language / LanguageBCP47
                                let v = String(decoding: b[edata..<(edata + Int(ez))], as: UTF8.self)
                                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0 ")).lowercased()
                                if eid == 0x22B59C { lang = v } else { bcp = v }
                            }
                            e = edata + Int(ez)
                        }
                        if typeAt >= 0, type == 0x11 { out.subtitles.append(Int64(typeAt)) }
                        if typeAt >= 0, type == 0x02 { audio.append((Int64(typeAt), bcp.isEmpty ? lang : bcp)) }
                    }
                    t = tend
                }
                func english(_ l: String) -> Bool { l.isEmpty || l == "und" || l == "eng" || l == "en" || l.hasPrefix("en-") }
                out.audioLanguages = audio.map { $0.1.isEmpty ? "unmarked" : $0.1 }
                if audio.contains(where: { english($0.1) && !$0.1.isEmpty && $0.1 != "und" })
                    || audio.contains(where: { $0.1.isEmpty }) && audio.count > 1 {
                    out.foreignAudio = audio.filter { !english($0.1) }.map { $0.0 }
                }
                break
            }
            i = end
        }
        return out
    }
}
