import CoreServices
import Foundation
import os

let log = Logger(subsystem: "com.local.quickfind", category: "index")

/// Owns the index and serializes every read and write on one queue. Coordinates the
/// startup cache load, full rescans, live FSEvents updates, cache saving and searches.
final class IndexStore {
    struct Status {
        var count = 0
        var indexing = false
        var progress = 0
        var error: String?
        var revision = 0   // bumped whenever the index content (or its ranking) changes
        var lastFullScan: Date?
        // Cloud folders
        var cloudScanning = false
        var cloudDeep = false
        var cloudProgress = 0
        var cloudItems = 0
        var cloudSkipped = 0       // folders whose listing isn't on this Mac
        var lastCloudScan: Date?
    }

    /// What gets indexed. Changing any indexing setting means creating a new store.
    let config: Config
    /// Ranking/search settings that can change while running (Preferences → Ranking, General).
    private var live: Config
    private let liveLock = NSLock()
    private var liveConfig: Config { liveLock.lock(); defer { liveLock.unlock() }; return live }
    /// Current settings, including live ranking changes.
    var settings: Config { liveConfig }
    private let excluder: ExcludeMatcher
    private let watcherExclusions: [String]
    private let queue = DispatchQueue(label: "quickfind.index", qos: .userInitiated)
    private var index: FileIndex
    private var watcher: FSWatcher?
    private var rescanning = false
    private var stopped = false
    private var changesDuringRescan: [FSWatcher.Change] = []
    private var saveWork: DispatchWorkItem?
    private var dirty = false
    private var lastEventId: FSEventStreamEventId = 0
    private var lastFullScan: Date?
    private var lastCloudScan: Date?
    private var cloudScanning = false
    private var changesDuringCloudScan: [FSWatcher.Change] = []
    private let cloudQueue = DispatchQueue(label: "quickfind.cloud", qos: .background)
    private let cloudFolders: [String]
    // Resolved once: these properties touch the disk (realpath), so not per event.
    private let localRoots: [String]
    private let allRoots: [String]
    private var watcherLatency = 1.0
    private var onBattery = false
    private var interactive = false
    private var saveInterval: Double = 120   // at most one cache write per interval while changes keep coming
    private var pendingCrawls = Set<String>()
    private let crawlQueue = DispatchQueue(label: "quickfind.crawl", qos: .utility)
    private var cacheReady = IndexCache.isAvailable
    private let generation = Generation()
    private let fzf = FzfRunner()

    private let statusLock = NSLock()
    private var _status = Status()
    var status: Status { statusLock.lock(); defer { statusLock.unlock() }; return _status }
    private var statusObservers: [(Status) -> Void] = []   // main queue only

    /// Registers a handler called on the main queue whenever the status changes.
    func observeStatus(_ handler: @escaping (Status) -> Void) {
        statusObservers.append(handler)
        handler(status)
    }

    init(config: Config) {
        self.config = config
        self.live = config
        self.excluder = ExcludeMatcher(config: config)
        self.watcherExclusions = excluder.watcherExclusions
        self.cloudFolders = config.expandedCloudFolders
        self.localRoots = config.expandedRoots
        self.allRoots = config.allRoots
        self.index = FileIndex(roots: allRoots, downrank: DownrankRules(config: config))
    }

    func start() {
        if config.resolvedFd == nil {
            updateStatus { $0.error = "fd not found. Install it with: brew install fd" }
            return
        }
        queue.async {
            let t0 = Date()
            var since: FSEventStreamEventId?
            let rules = DownrankRules(config: self.liveConfig)
            if let (cached, eventId, scanned, cloudScanned) = autoreleasepool(invoking: {
                IndexCache.loadWithEventId(config: self.config, downrank: rules) }) {
                self.index = cached
                self.lastFullScan = scanned
                self.lastCloudScan = cloudScanned
                let cloudItems = self.cloudFolders.isEmpty ? 0 : self.countUnderCloud(cached)
                self.updateStatus { $0.lastFullScan = scanned; $0.lastCloudScan = cloudScanned; $0.cloudItems = cloudItems }
                log.notice("Loaded \(cached.aliveCount) entries from cache in \(Date().timeIntervalSince(t0), format: .fixed(precision: 2))s")
                self.updateStatus { $0.count = cached.aliveCount; $0.revision += 1 }
                // Replay changes since the cache was written rather than re-crawling everything.
                if eventId > 0 && eventId <= FSWatcher.currentEventId {
                    since = eventId
                    self.lastEventId = eventId
                }
            }
            self.startWatcher(since: since)
            if since == nil { self.rescan() }
        }
    }

    /// Call on `queue`.
    private func startWatcher(since: FSEventStreamEventId?) {
        watcher?.stop()
        watcher = FSWatcher(roots: allRoots, since: since, exclusions: watcherExclusions,
                            latency: watcherLatency) { [weak self] batch in
            self?.queue.async { self?.handle(batch) }
        }
    }

    /// On battery, pick up file-system changes in batches further apart (unless the window
    /// is in use) and write the cache less often.
    func setOnBattery(_ onBattery: Bool) {
        queue.async {
            self.onBattery = onBattery
            self.saveInterval = onBattery ? 600 : 120
            self.applyLatency()
        }
    }

    /// While the search window is in use, changes are picked up almost immediately, on battery
    /// too. Becoming interactive first delivers anything FSEvents is holding back, so a search
    /// started right after this already sees it. Main thread.
    func setInteractive(_ on: Bool) {
        if on { queue.sync { watcher?.flush() } }   // queues the pending changes ahead of any search
        queue.async {
            self.interactive = on
            self.applyLatency()
        }
    }

    /// How long FSEvents may batch changes: 0.2 s while in use, 1 s in the background on power,
    /// `batteryUpdateSeconds` in the background on battery. Call on `queue`.
    private func applyLatency() {
        let latency = interactive ? 0.2 : (onBattery ? Double(max(1, liveConfig.batteryUpdateSeconds)) : 1.0)
        guard latency != watcherLatency, !stopped else { return }
        watcherLatency = latency
        // Restart from the last processed event, so nothing is missed.
        if watcher != nil { startWatcher(since: lastEventId > 0 ? lastEventId : nil) }
        log.notice("Picking up file changes every \(latency, format: .fixed(precision: 1))s")
    }

    /// For tests: the current FSEvents batching interval.
    var currentLatency: Double { queue.sync { watcherLatency } }

    func stop() {
        queue.sync {
            stopped = true
            watcher?.stop()
            watcher = nil
            saveWork?.cancel()
        }
        fzf.cancel()
    }

    /// Writes the cache now if there are unsaved changes (call on quit).
    func flush() {
        queue.sync {
            guard dirty, !rescanning else { return }
            saveWork?.cancel()
            dirty = false
            IndexCache.save(paths: index.serialized(), attrs: index.serializedAttrs(),
                            fingerprint: config.indexFingerprint, eventId: lastEventId, lastFullScan: lastFullScan,
                            lastCloudScan: lastCloudScan)
        }
    }

    // MARK: - Rescan

    func rescan() {
        queue.async {
            guard !self.rescanning, !self.stopped else { return }
            self.rescanning = true
            self.changesDuringRescan = []
            // Everything before this point will be captured by the crawl itself.
            self.lastEventId = max(self.lastEventId, FSWatcher.currentEventId)
            self.updateStatus { $0.indexing = true; $0.progress = 0 }
            let hint = self.index.aliveCount > 0 ? self.index.sizeHint : nil
            let rules = DownrankRules(config: self.liveConfig)
            DispatchQueue.global(qos: .utility).async {
                let t0 = Date()
                let fresh = Indexer.buildIndex(config: self.config, downrank: rules, sizeHint: hint, progress: { n in
                    self.updateStatus { $0.progress = n }
                }, cancelled: { self.stopped })
                self.queue.async {
                    self.rescanning = false
                    guard let fresh, !self.stopped else {
                        self.updateStatus { $0.indexing = false }
                        return
                    }
                    // Replay changes that arrived while fd was crawling.
                    let pending = self.changesDuringRescan
                    self.changesDuringRescan = []
                    for c in pending { self.apply(c, to: fresh) }
                    // Ranking rules may have changed while crawling.
                    if fresh.downrank.folders != self.index.downrank.folders
                        || fresh.downrank.exemptFolders != self.index.downrank.exemptFolders
                        || fresh.downrank.itemPatterns.map(\.text) != self.index.downrank.itemPatterns.map(\.text)
                        || fresh.downrank.contentsPatterns.map(\.text) != self.index.downrank.contentsPatterns.map(\.text) {
                        fresh.applyDownrank(self.index.downrank)
                    }
                    self.index = fresh
                    self.lastFullScan = Date()
                    let scanned = self.lastFullScan
                    if !self.cloudFolders.isEmpty { self.lastCloudScan = scanned }
                    let cloudItems = self.cloudFolders.isEmpty ? 0 : self.countUnderCloud(fresh)
                    log.notice("Rescan: \(fresh.aliveCount) entries in \(Date().timeIntervalSince(t0), format: .fixed(precision: 1))s")
                    self.updateStatus {
                        $0.indexing = false; $0.count = fresh.aliveCount; $0.revision += 1; $0.lastFullScan = scanned
                        if !self.cloudFolders.isEmpty {
                            $0.lastCloudScan = scanned; $0.cloudSkipped = fresh.cloudSkipped; $0.cloudItems = cloudItems
                        }
                    }
                    self.saveCache(immediately: true)
                }
            }
        }
    }

    // MARK: - Live updates

    private func handle(_ batch: FSWatcher.Batch) {
        guard !stopped else { return }
        lastEventId = max(lastEventId, batch.lastEventId)
        if batch.historyInvalid {
            log.notice("FSEvents history unavailable; rescanning")
            rescan()
        }
        var seen = Set<String>()
        var changed = false
        for c in batch.changes where seen.insert(c.path).inserted || c.rescanSubtree {
            if rescanning { changesDuringRescan.append(c) }
            if cloudScanning && isCloud(c.path) { changesDuringCloudScan.append(c) }
            changed = apply(c, to: index) || changed
        }
        if changed {
            dirty = true
            updateStatus { $0.count = self.index.aliveCount; $0.revision += 1 }
            saveCache()
        }
    }

    private func isCloud(_ path: String) -> Bool {
        cloudFolders.contains { Config.isUnder(path, $0) }
    }

    private func countUnderCloud(_ idx: FileIndex) -> Int {
        var n = 0
        for f in cloudFolders {
            guard let d = idx.dirLookup[f] else { continue }
            n += idx.countDescendants(of: Int(d))
        }
        return n
    }

    @discardableResult
    private func apply(_ c: FSWatcher.Change, to idx: FileIndex) -> Bool {
        let path = c.path
        if cloudFolders.contains(path) {
            // Lost events at a cloud folder: re-crawl just the cloud folders (no downloads).
            if c.rescanSubtree { rescanCloud(deep: false) }
            if !localRoots.contains(where: { Config.isUnder(path, $0) }) { return false }
        }
        if localRoots.contains(path) {
            if c.rescanSubtree { rescan() }
            return false
        }
        if excluder.isExcluded(path) { return false }
        var st = stat()
        guard lstat(path, &st) == 0 else { return idx.remove(path) }
        let isDir = (st.st_mode & S_IFMT) == S_IFDIR
        let wasPresent = idx.lookup(path) != nil
        let changed = idx.insert(path, isDir: isDir, mtime: UInt32(clamping: st.st_mtimespec.tv_sec),
                                 size: UInt64(max(0, st.st_size)))
        // Crawl a folder's contents only if it was moved in from elsewhere or FSEvents lost
        // detail. Newly created folders report their own contents as separate events, so
        // crawling them too would just spawn redundant fd processes.
        if isDir && (c.rescanSubtree || (!wasPresent && c.renamed)) { scheduleSubtreeCrawl(path) }
        return changed
    }

    /// Crawls a folder on a background queue (never blocking searches), then swaps its
    /// contents into the index. Nested requests are coalesced. Call on `queue`.
    private func scheduleSubtreeCrawl(_ path: String) {
        if pendingCrawls.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return }
        pendingCrawls.insert(path)
        crawlQueue.async {
            let buf = self.crawlFiltered(path)
            self.queue.async {
                self.pendingCrawls.remove(path)
                guard !self.stopped, let i = self.index.lookup(path), self.index.entries[i].isDir else { return }
                self.index.clearContents(of: path)
                buf.withUnsafeBufferPointer { _ = self.index.bulkAdd($0) }
                self.dirty = true
                self.updateStatus { $0.count = self.index.aliveCount; $0.revision += 1 }
                self.saveCache()
            }
        }
    }

    /// fd's anchored excludes (e.g. "Library/Caches") are relative to the search root, so
    /// subtree crawl output is filtered through the excluder. Thread-safe (no index access).
    private func crawlFiltered(_ path: String) -> [UInt8] {
        // Inside a cloud folder, never use fd: CloudCrawler doesn't trigger downloads.
        if isCloud(path) {
            return CloudCrawler.crawl(folders: [path], excluder: excluder, cancelled: { self.stopped }).buffer
        }
        let tmp = FileIndex(roots: [path])   // only used to collect paths; ranking comes from the main index
        Indexer.crawl(root: path, config: config, into: tmp, cancelled: { self.stopped })
        var buf: [UInt8] = []
        let data = tmp.serialized()
        data.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            var start = 0
            for i in 0..<b.count where b[i] == 0 {
                let s = String(decoding: UnsafeBufferPointer(rebasing: b[start..<i]), as: UTF8.self)
                let clean = s.hasSuffix("/") ? String(s.dropLast()) : s
                if !excluder.isExcluded(clean) {
                    buf.append(contentsOf: UnsafeBufferPointer(rebasing: b[start...i]))
                }
                start = i + 1
            }
        }
        return buf
    }

    /// Writes the cache in the background. Throttled, not debounced: during constant file
    /// churn it still writes at most once per `saveInterval` (2 min on power, 10 on battery)
    /// instead of never. FSEvents replay covers anything newer after a restart.
    private func saveCache(immediately: Bool = false) {
        if immediately { saveWork?.cancel(); saveWork = nil }
        guard saveWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.saveWork = nil
            self.dirty = false
            let data = self.index.serialized()
            let attrs = self.index.serializedAttrs()
            let fp = self.config.indexFingerprint
            let eventId = self.lastEventId
            let scanned = self.lastFullScan
            let cloud = self.lastCloudScan
            DispatchQueue.global(qos: .utility).async {
                IndexCache.save(paths: data, attrs: attrs, fingerprint: fp, eventId: eventId,
                                lastFullScan: scanned, lastCloudScan: cloud)
                self.queue.async { self.cacheReady = true }
            }
        }
        saveWork = work
        queue.asyncAfter(deadline: .now() + (immediately ? 0 : saveInterval), execute: work)
    }

    // MARK: - Cloud folders

    /// Re-crawls only the cloud folders, without downloading anything (or, for a deep scan,
    /// fetching missing folder listings at a limited rate). `shouldStop` lets the system
    /// scheduler interrupt it; `completion(true)` means it finished. Runs at background priority.
    func rescanCloud(deep: Bool, shouldStop: @escaping () -> Bool = { false },
                     completion: ((Bool) -> Void)? = nil) {
        queue.async {
            guard !self.cloudFolders.isEmpty, !self.cloudScanning, !self.rescanning, !self.stopped else {
                completion?(self.cloudFolders.isEmpty)
                return
            }
            self.cloudScanning = true
            self.changesDuringCloudScan = []
            self.updateStatus { $0.cloudScanning = true; $0.cloudDeep = deep; $0.cloudProgress = 0 }
            let folders = self.cloudFolders
            let excluder = self.excluder
            self.cloudQueue.async {
                let t0 = Date()
                let r = CloudCrawler.crawl(folders: folders, excluder: excluder, deep: deep,
                                           cancelled: { self.stopped || shouldStop() },
                                           progress: { n in self.updateStatus { $0.cloudProgress = n } })
                self.queue.async {
                    self.cloudScanning = false
                    guard !r.cancelled, !self.stopped else {
                        self.updateStatus { $0.cloudScanning = false }
                        log.notice("Cloud scan interrupted; will retry")
                        completion?(false)
                        return
                    }
                    for f in folders { self.index.clearContents(of: f) }
                    r.buffer.withUnsafeBufferPointer { _ = self.index.bulkAdd($0) }
                    // Changes that arrived while crawling.
                    let pending = self.changesDuringCloudScan
                    self.changesDuringCloudScan = []
                    for c in pending { self.apply(c, to: self.index) }
                    self.index.cloudSkipped = r.skippedDataless
                    self.lastCloudScan = Date()
                    self.dirty = true
                    let scanned = self.lastCloudScan
                    log.notice("""
                        Cloud scan\(deep ? " (deep)" : ""): \(r.entries) items, \(r.skippedDataless) folders not \
                        available offline, \(r.fetchedListings) listings fetched, \
                        \(Date().timeIntervalSince(t0), format: .fixed(precision: 1))s
                        """)
                    self.updateStatus {
                        $0.cloudScanning = false; $0.count = self.index.aliveCount; $0.revision += 1
                        $0.lastCloudScan = scanned; $0.cloudItems = r.entries; $0.cloudSkipped = r.skippedDataless
                    }
                    self.saveCache(immediately: true)
                    completion?(true)
                }
            }
        }
    }

    // MARK: - Live settings

    /// Applies ranking and general settings without a rescan. Indexing settings
    /// (`indexFingerprint`) must be unchanged; those need a new store.
    func updateSettings(_ newConfig: Config) {
        liveLock.lock()
        let old = live
        live = newConfig
        liveLock.unlock()
        let rulesChanged = old.downrankedFolders != newConfig.downrankedFolders
            || old.downrankedNames != newConfig.downrankedNames
            || old.cloudIgnoresDownrankedFolders != newConfig.cloudIgnoresDownrankedFolders
        queue.async {
            if rulesChanged {
                let t0 = Date()
                self.index.applyDownrank(DownrankRules(config: newConfig))
                log.notice("Re-applied downrank rules in \(Date().timeIntervalSince(t0), format: .fixed(precision: 2))s")
            }
            self.updateStatus { $0.revision += 1 }
        }
    }

    /// Why a path is downranked under the current rules (for tooltips), or nil.
    func downrankReason(for path: String, isDir: Bool) -> String? {
        DownrankRules(config: liveConfig).reason(for: path, isDir: isDir)
    }

    // MARK: - Search

    /// Runs a search; `completion` is called on the main queue only if no newer search started.
    /// An empty query lists recently modified files (or everything in `sort` order).
    /// Fuzzy results come back in fzf's order; the caller re-sorts them if needed.
    /// `matchPath` matches every term against the full path instead of the name.
    func search(_ text: String, fuzzy: Bool, matchPath: Bool = false, sort: SortMode = .relevance,
                completion: @escaping (SearchOutput) -> Void) {
        let gen = generation.next()
        let isCancelled = { [generation] in generation.current != gen }
        let settings = liveConfig
        let limit = max(1, settings.maxResults)
        let options = SearchOptions(config: settings)
        let rules = DownrankRules(config: settings)
        let deliver: (SearchOutput) -> Void = { out in
            DispatchQueue.main.async { if !isCancelled() { completion(out) } }
        }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let t0 = DispatchTime.now()
        let elapsed = { Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6 }

        if fuzzy && !trimmed.isEmpty {
            guard let fzfPath = config.resolvedFzf else {
                updateStatus { $0.error = "fzf not found. Install it with: brew install fzf" }
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                guard IndexCache.isAvailable else { return }
                guard let r = self.fzf.run(query: trimmed, matchPath: matchPath, fzfPath: fzfPath, input: IndexCache.pathsURL,
                                           limit: limit, isCancelled: isCancelled) else { return }
                for res in r.results { res.downranked = rules.reason(for: res.path, isDir: res.isDir) != nil }
                let ms = elapsed()
                log.debug("fzf '\(trimmed, privacy: .public)': \(r.results.count) in \(ms, format: .fixed(precision: 1))ms")
                deliver(SearchOutput(results: r.results, total: r.results.count, truncated: r.truncated,
                                     milliseconds: ms, generation: gen))
            }
        } else {
            fzf.cancel()
            queue.async {
                if isCancelled() { return }
                let q = ParsedQuery(trimmed, matchPath: matchPath)
                guard let r = self.index.search(q, sort: sort, options: options,
                                                limit: limit, isCancelled: isCancelled) else { return }
                let results = r.indices.map { self.index.makeResult($0) }
                let ms = elapsed()
                log.debug("search '\(trimmed, privacy: .public)': \(r.total) in \(ms, format: .fixed(precision: 1))ms")
                deliver(SearchOutput(results: results, total: r.total, truncated: r.total > results.count,
                                     milliseconds: ms, generation: gen))
            }
        }
    }

    private func updateStatus(_ f: (inout Status) -> Void) {
        statusLock.lock()
        f(&_status)
        let s = _status
        statusLock.unlock()
        DispatchQueue.main.async { self.statusObservers.forEach { $0(s) } }
    }
}
