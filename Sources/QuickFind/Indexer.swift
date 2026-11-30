import Foundation

/// Runs `fd` over each root and streams its NUL-separated output into a FileIndex.
enum Indexer {
    static func fdArguments(config: Config, root: String) -> [String] {
        var args = ["-0", "--absolute-path"]
        // Without --no-ignore fd would skip everything listed in .gitignore/.ignore files.
        if !config.respectGitignore { args.append("--no-ignore") }
        if config.includeHidden { args.append("-H") }
        for n in config.excludedNames where !n.trimmingCharacters(in: .whitespaces).isEmpty {
            args += ["--exclude", n.trimmingCharacters(in: .whitespaces)]
        }
        // fd anchors a leading "/" in an exclude glob to the search root.
        let prefix = root == "/" ? "/" : root + "/"
        // Cloud folders are crawled separately by CloudCrawler, which never triggers downloads.
        for f in config.expandedExcludedFolders + config.expandedCloudFolders where f.hasPrefix(prefix) {
            args += ["--exclude", "/" + f.dropFirst(prefix.count)]
        }
        args += [".", root]
        return args
    }

    /// Crawls `root` with fd, adding everything into `index`. `progress` is called with the
    /// running entry count. Blocks until fd exits. Returns false if fd could not be run.
    @discardableResult
    static func crawl(root: String, config: Config, into index: FileIndex,
                      progress: ((Int) -> Void)? = nil, cancelled: () -> Bool = { false }) -> Bool {
        guard let fd = config.resolvedFd else { return false }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: fd)
        proc.arguments = fdArguments(config: config, root: root)
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return false }

        let handle = pipe.fileHandleForReading
        var pending: [UInt8] = []
        var lastReport = 0
        var done = false
        while !done {
            // availableData returns autoreleased buffers; drain them every chunk.
            autoreleasepool {
                if cancelled() { proc.terminate(); done = true; return }
                let chunk = handle.availableData
                if chunk.isEmpty { done = true; return }
                pending.append(contentsOf: chunk)
                // Batch up ~1 MB so the parallel lstat pass has enough work per call.
                if pending.count < 1 << 20 { return }
                let used = pending.withUnsafeBufferPointer { index.bulkAdd($0) }
                pending.removeFirst(used)
                if let progress, index.aliveCount - lastReport > 20_000 {
                    lastReport = index.aliveCount
                    progress(index.aliveCount)
                }
            }
        }
        if !pending.isEmpty { _ = pending.withUnsafeBufferPointer { index.bulkAdd($0) } }
        proc.waitUntilExit()
        return true
    }

    /// Full rebuild into a fresh index.
    static func buildIndex(config: Config, downrank: DownrankRules? = nil,
                           sizeHint: (entries: Int, nameBytes: Int, dirBytes: Int)? = nil,
                           progress: ((Int) -> Void)? = nil,
                           cancelled: () -> Bool = { false }) -> FileIndex? {
        let index = FileIndex(roots: config.allRoots, downrank: downrank ?? DownrankRules(config: config))
        if let h = sizeHint { index.reserve(entries: h.entries, nameBytes: h.nameBytes, dirBytes: h.dirBytes) }
        for r in config.expandedRoots {
            if !crawl(root: r, config: config, into: index, progress: progress, cancelled: cancelled) { return nil }
            if cancelled() { return nil }
        }
        let cloud = config.expandedCloudFolders
        if !cloud.isEmpty {
            let base = index.aliveCount
            let r = CloudCrawler.crawl(folders: cloud, excluder: ExcludeMatcher(config: config),
                                       cancelled: cancelled, progress: { progress?(base + $0) })
            if r.cancelled { return nil }
            r.buffer.withUnsafeBufferPointer { _ = index.bulkAdd($0) }
            index.cloudSkipped = r.skippedDataless
            log.notice("Cloud crawl: \(r.entries) items, \(r.skippedDataless) folders not available offline")
        }
        index.compact()
        return index
    }
}

/// On-disk cache in ~/Library/Caches/QuickFind.
enum IndexCache {
    static var directory: URL {
        if let override = ProcessInfo.processInfo.environment["QF_CACHE_DIR"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuickFind", isDirectory: true)
    }
    static var pathsURL: URL { directory.appendingPathComponent("paths.bin") }
    static var metaURL: URL { directory.appendingPathComponent("meta.txt") }
    static var attrsURL: URL { directory.appendingPathComponent("attrs.bin") }
    static let formatVersion = "v2"

    /// `eventId` is the last FSEvents ID reflected in `data`, so the next launch can replay
    /// only what changed since instead of re-crawling everything.
    static func save(paths: Data, attrs: Data, fingerprint: String, eventId: UInt64 = 0, lastFullScan: Date? = nil,
                     lastCloudScan: Date? = nil) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Atomic replace: a running fzf keeps reading the old file safely.
        try? paths.write(to: pathsURL, options: .atomic)
        try? attrs.write(to: attrsURL, options: .atomic)
        let scan = lastFullScan.map { String(Int($0.timeIntervalSince1970)) } ?? ""
        let cloud = lastCloudScan.map { String(Int($0.timeIntervalSince1970)) } ?? ""
        try? "\(formatVersion)\n\(fingerprint)\n\(eventId)\n\(scan)\n\(cloud)"
            .write(to: metaURL, atomically: true, encoding: .utf8)
    }

    /// Serializes and writes synchronously (for the CLI tools and quitting).
    static func save(index: FileIndex, fingerprint: String, eventId: UInt64 = 0) {
        save(paths: index.serialized(), attrs: index.serializedAttrs(), fingerprint: fingerprint, eventId: eventId)
    }

    static func load(config: Config) -> FileIndex? { loadWithEventId(config: config)?.index }

    static func loadWithEventId(config: Config, downrank: DownrankRules? = nil)
        -> (index: FileIndex, eventId: UInt64, lastFullScan: Date?, lastCloudScan: Date?)? {
        guard let meta = try? String(contentsOf: metaURL, encoding: .utf8) else { return nil }
        let lines = meta.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 3, lines[0] == formatVersion, lines[1] == config.indexFingerprint,
              let data = try? Data(contentsOf: pathsURL, options: .mappedIfSafe),
              let attrs = try? Data(contentsOf: attrsURL) else { return nil }
        let index = FileIndex(roots: config.allRoots, downrank: downrank ?? DownrankRules(config: config))
        index.statOnAdd = false
        data.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: UInt8.self)
            // Pre-pass: count entries and file-name bytes so the arrays are allocated once.
            var count = 0, nameBytes = 0, lastSlash = -1, prev = -1
            for i in 0..<buf.count {
                let b = buf[i]
                if b == UInt8(ascii: "/") && i + 1 < buf.count && buf[i + 1] != 0 { lastSlash = i }
                else if b == 0 { count += 1; nameBytes += max(0, i - lastSlash - 1); prev = i; lastSlash = prev }
            }
            index.reserve(entries: count, nameBytes: nameBytes, dirBytes: max(1 << 20, (buf.count - nameBytes) / 8))
            _ = index.bulkAdd(buf)
        }
        guard index.loadAttrs(attrs) else { return nil }
        index.statOnAdd = true
        index.compact()
        let scan = lines.count > 3 ? Double(lines[3]).map { Date(timeIntervalSince1970: $0) } : nil
        let cloud = lines.count > 4 ? Double(lines[4]).map { Date(timeIntervalSince1970: $0) } : nil
        return (index, UInt64(lines[2]) ?? 0, scan, cloud)
    }

    static var isAvailable: Bool { FileManager.default.fileExists(atPath: pathsURL.path) }
}
