import Foundation

/// One row in the results list. Size/date are read lazily, only for rows that get displayed.
final class SearchResult {
    let path: String
    let name: String
    let folder: String
    let isDir: Bool
    /// Matches a downranked rule (shown dimmed in the list).
    var downranked = false
    private var attrsLoaded = false
    private var _size: Int64 = 0
    private var _modified: Date?

    init(path: String, name: String, folder: String, isDir: Bool) {
        self.path = path; self.name = name; self.folder = folder; self.isDir = isDir
    }

    convenience init(path: String, isDir: Bool) {
        let ns = path as NSString
        let folder = ns.deletingLastPathComponent
        self.init(path: path, name: ns.lastPathComponent, folder: folder.isEmpty ? "/" : folder, isDir: isDir)
    }

    var url: URL { URL(fileURLWithPath: path, isDirectory: isDir) }

    private func loadAttrs() {
        guard !attrsLoaded else { return }
        attrsLoaded = true
        var st = stat()
        if lstat(path, &st) == 0 {
            _size = Int64(st.st_size)
            _modified = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
        }
    }

    var size: Int64? { loadAttrs(); return isDir ? nil : _size }
    var modified: Date? { loadAttrs(); return _modified }
}

/// Result order. Date and size orders are applied to the whole match set inside the index,
/// so "newest first" really means the newest matches, not just a re-sort of the top few.
enum SortMode: Equatable {
    case relevance
    case modified(ascending: Bool)
    case size(ascending: Bool)
}

/// How the user's downranked rules affect a search (all set in Preferences → Ranking).
struct SearchOptions {
    var downrankInRelevance = true
    var downrankInDateSizeSorts = true
    var hideDownrankedWhenEmpty = true
    var hideFoldersWhenEmpty = true

    static let plain = SearchOptions(downrankInRelevance: false, downrankInDateSizeSorts: false,
                                     hideDownrankedWhenEmpty: false, hideFoldersWhenEmpty: false)

    init(downrankInRelevance: Bool = true, downrankInDateSizeSorts: Bool = true,
         hideDownrankedWhenEmpty: Bool = true, hideFoldersWhenEmpty: Bool = true) {
        self.downrankInRelevance = downrankInRelevance
        self.downrankInDateSizeSorts = downrankInDateSizeSorts
        self.hideDownrankedWhenEmpty = hideDownrankedWhenEmpty
        self.hideFoldersWhenEmpty = hideFoldersWhenEmpty
    }

    init(config: Config) {
        self.init(downrankInRelevance: config.downrankInRelevance,
                  downrankInDateSizeSorts: config.downrankInDateSizeSorts,
                  hideDownrankedWhenEmpty: config.hideDownrankedWhenEmpty,
                  hideFoldersWhenEmpty: config.hideFoldersWhenEmpty)
    }
}

struct SearchOutput {
    var results: [SearchResult]
    var total: Int
    var truncated: Bool
    var milliseconds: Double
    var generation: Int
}

/// Monotonic search counter: a newer keystroke cancels the search in flight.
final class Generation {
    private var value = 0
    private let lock = NSLock()
    func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
    var current: Int { lock.lock(); defer { lock.unlock() }; return value }
}

// MARK: - Everything-style substring query

/// Query syntax (case-insensitive):
///   foo bar        both "foo" and "bar" appear in the file name
///   src/main       a token containing "/" is matched against the full path ("~" = home)
///   !tmp           exclude names containing "tmp" (also works with path tokens)
///   ext:pdf;docx   extension filter
///   file: folder:  only files / only folders
///   "two words"    quotes keep spaces inside a token
/// With `matchPath` (⌘P), every term is matched against the full path.
struct ParsedQuery {
    var buffer: [UInt8] = []
    var namePos: [(Int, Int)] = []
    var nameNeg: [(Int, Int)] = []
    var pathPos: [(Int, Int)] = []
    var pathNeg: [(Int, Int)] = []
    var exts: [(Int, Int)] = []
    var typeFilter = 0   // 0 any, 1 files, 2 folders
    var rankToken: (Int, Int)?

    var isEmpty: Bool {
        namePos.isEmpty && nameNeg.isEmpty && pathPos.isEmpty && pathNeg.isEmpty && exts.isEmpty && typeFilter == 0
    }

    init(_ text: String, matchPath: Bool = false) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for raw in ParsedQuery.tokenize(text) {
            var tok = raw
            let lower = tok.lowercased()
            if lower == "file:" || lower == "files:" { typeFilter = 1; continue }
            if lower == "folder:" || lower == "folders:" || lower == "dir:" { typeFilter = 2; continue }
            if lower.hasPrefix("ext:") {
                for e in lower.dropFirst(4).split(separator: ";") where !e.isEmpty {
                    exts.append(add("." + e.trimmingCharacters(in: CharacterSet(charactersIn: "."))))
                }
                continue
            }
            var negate = false
            if tok.hasPrefix("!") { negate = true; tok.removeFirst() }
            if tok.isEmpty { continue }
            if tok.hasPrefix("~") { tok = home + tok.dropFirst() }
            let isPath = matchPath || tok.contains("/")
            let r = add(FileIndex.normalizeForMatch(tok))
            switch (isPath, negate) {
            case (false, false): namePos.append(r); if rankToken == nil { rankToken = r }
            case (false, true): nameNeg.append(r)
            case (true, false):
                pathPos.append(r)
                // Name matches still rank first in path mode.
                if rankToken == nil && !tok.contains("/") { rankToken = r }
            case (true, true): pathNeg.append(r)
            }
        }
    }

    private mutating func add(_ s: String) -> (Int, Int) {
        let off = buffer.count
        buffer.append(contentsOf: s.utf8)
        return (off, buffer.count - off)
    }

    static func tokenize(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var inQuote = false
        for ch in s {
            if ch == "\"" { inQuote.toggle(); continue }
            if ch.isWhitespace && !inQuote {
                if !cur.isEmpty { out.append(cur); cur = "" }
            } else {
                cur.append(ch)
            }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
}

extension FileIndex {
    /// Multi-threaded substring search. Returns sort keys of the best `limit` matches plus the
    /// total match count, or nil if cancelled. Sort key (lower is better), packed in a UInt64:
    ///   rank (exact name / prefix / substring) | downranked | name length | path length | entry index
    /// With an empty query, lists everything in the given sort order (newest first for
    /// `.relevance`), optionally hiding downranked items and folders (see SearchOptions).
    func search(_ q: ParsedQuery, sort requestedSort: SortMode = .relevance, options: SearchOptions = .plain,
                limit: Int, isCancelled: () -> Bool) -> (indices: [Int], total: Int)? {
        let n = entries.count
        if n == 0 { return ([], 0) }
        var sort = requestedSort
        let emptyQuery = q.isEmpty
        if emptyQuery && sort == .relevance { sort = .modified(ascending: false) }
        let hideDownranked = emptyQuery && options.hideDownrankedWhenEmpty
        let downrankRelevance = options.downrankInRelevance
        let downrankSorts = options.downrankInDateSizeSorts
        let sortKind: Int
        var descending = false
        switch sort {
        case .relevance: sortKind = 0
        case .modified(let asc): sortKind = 1; descending = !asc
        case .size(let asc): sortKind = 2; descending = !asc
        }
        let chunks = max(1, min(ProcessInfo.processInfo.activeProcessorCount * 4, n / 4096))
        var chunkKeys = [[UInt64]](repeating: [], count: chunks)
        var chunkTotals = [Int](repeating: 0, count: chunks)
        let needPath = !q.pathPos.isEmpty || !q.pathNeg.isEmpty

        // Copy token lists into raw memory: iterating Swift arrays inside the parallel loop
        // causes retain/release traffic on shared buffers, which serializes the threads.
        struct Toks {
            let base: UnsafeMutablePointer<(Int, Int)>
            let count: Int
            init(_ a: [(Int, Int)]) {
                base = .allocate(capacity: max(1, a.count))
                base.initialize(from: a, count: a.count)
                count = a.count
            }
            func free() { base.deallocate() }
        }
        let namePos = Toks(q.namePos), nameNeg = Toks(q.nameNeg), pathPos = Toks(q.pathPos)
        let pathNeg = Toks(q.pathNeg), exts = Toks(q.exts)
        defer { [namePos, nameNeg, pathPos, pathNeg, exts].forEach { $0.free() } }
        let typeFilter = emptyQuery && options.hideFoldersWhenEmpty && q.typeFilter == 0 ? 1 : q.typeFilter
        let rankOff = q.rankToken?.0 ?? 0
        let rankLen = q.rankToken?.1 ?? -1
        let tokCopy = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, q.buffer.count))
        tokCopy.initialize(from: q.buffer, count: q.buffer.count)
        defer { tokCopy.deallocate() }
        let tokBase = UnsafePointer(tokCopy)

        lowerNames.withUnsafeBufferPointer { ln in
        dirLower.withUnsafeBufferPointer { dl in
        mtimes.withUnsafeBufferPointer { mt in
        sizes.withUnsafeBufferPointer { sz in
        entries.withUnsafeBufferPointer { es in
        dirs.withUnsafeBufferPointer { ds in
        chunkKeys.withUnsafeMutableBufferPointer { ck in
        chunkTotals.withUnsafeMutableBufferPointer { ct in
            let lnBase = ln.baseAddress!, dlBase = dl.baseAddress!
            let esBase = es.baseAddress!, dsBase = ds.baseAddress!
            let mtBase = mt.baseAddress!, szBase = sz.baseAddress!
            DispatchQueue.concurrentPerform(iterations: chunks) { c in
                let lo = c * n / chunks
                let hi = (c + 1) * n / chunks
                var keys: [UInt64] = []
                var total = 0
                let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
                defer { scratch.deallocate() }
                var i = lo - 1
                entryLoop: while true {
                    i += 1
                    if i >= hi { break }
                    if (i & 8191) == 0 && isCancelled() { return }
                    let e = esBase[i]
                    if !e.alive { continue }
                    if typeFilter == 1 && e.isDir { continue }
                    if typeFilter == 2 && !e.isDir { continue }
                    let np = lnBase + Int(e.lowerOff)
                    let nl = Int(e.lowerLen)
                    var k = 0
                    while k < namePos.count {
                        let (o, l) = namePos.base[k]
                        if memmem(np, nl, tokBase + o, l) == nil { continue entryLoop }
                        k += 1
                    }
                    k = 0
                    while k < nameNeg.count {
                        let (o, l) = nameNeg.base[k]
                        if memmem(np, nl, tokBase + o, l) != nil { continue entryLoop }
                        k += 1
                    }
                    if exts.count > 0 {
                        var hit = false
                        k = 0
                        while k < exts.count {
                            let (o, l) = exts.base[k]
                            if nl > l && memcmp(np + nl - l, tokBase + o, l) == 0 { hit = true; break }
                            k += 1
                        }
                        if !hit { continue }
                    }
                    let d = dsBase[Int(e.parent)]
                    if hideDownranked && e.downranked { continue }
                    let pathLen = Int(d.lowerLen) + 1 + nl
                    if needPath {
                        if pathLen > 4096 { continue }
                        memcpy(scratch, dlBase + Int(d.lowerOff), Int(d.lowerLen))
                        scratch[Int(d.lowerLen)] = UInt8(ascii: "/")
                        memcpy(scratch + Int(d.lowerLen) + 1, np, nl)
                        k = 0
                        while k < pathPos.count {
                            let (o, l) = pathPos.base[k]
                            if memmem(scratch, pathLen, tokBase + o, l) == nil { continue entryLoop }
                            k += 1
                        }
                        k = 0
                        while k < pathNeg.count {
                            let (o, l) = pathNeg.base[k]
                            if memmem(scratch, pathLen, tokBase + o, l) != nil { continue entryLoop }
                            k += 1
                        }
                    }
                    total += 1
                    let key: UInt64
                    if sortKind == 0 {
                        var rank: UInt64 = 2
                        if rankLen >= 0 && nl >= rankLen && memcmp(np, tokBase + rankOff, rankLen) == 0 {
                            rank = nl == rankLen ? 0 : 1
                        }
                        key = (rank << 54) | ((downrankRelevance && e.downranked ? 1 : 0) << 53)
                            | (UInt64(min(nl, 1023)) << 43) | (UInt64(min(pathLen, 2047)) << 32) | UInt64(i)
                    } else {
                        // Layout: downranked (1 bit, only if that option is on) | value (32 bits,
                        // inverted for descending) | entry index (31 bits).
                        let v: UInt32 = sortKind == 1 ? mtBase[i] : UInt32(clamping: szBase[i] >> 10)
                        let down: UInt64 = downrankSorts && e.downranked ? 1 : 0
                        key = (down << 63) | (UInt64(descending ? ~v : v) << 31) | UInt64(i)
                    }
                    keys.append(key)
                    // Bound memory for very broad queries.
                    if keys.count >= limit * 8 { keys.sort(); keys.removeLast(keys.count - limit) }
                }
                if keys.count > limit { keys.sort(); keys.removeLast(keys.count - limit) }
                ck[c] = keys
                ct[c] = total
            }
        }}}}}}}}

        if isCancelled() { return nil }
        var all = chunkKeys.flatMap { $0 }
        all.sort()
        if all.count > limit { all.removeLast(all.count - limit) }
        let indexMask: UInt64 = sortKind == 0 ? 0xFFFF_FFFF : 0x7FFF_FFFF
        return (all.map { Int($0 & indexMask) }, chunkTotals.reduce(0, +))
    }

    func makeResult(_ idx: Int) -> SearchResult {
        let n = name(of: idx)
        let f = folder(of: idx)
        let r = SearchResult(path: (f == "/" ? "" : f) + "/" + n, name: n, folder: f, isDir: entries[idx].isDir)
        r.downranked = entries[idx].downranked
        return r
    }
}

// MARK: - fzf fuzzy mode

/// Runs `fzf --filter` against the cached path list. Only one fzf runs at a time;
/// starting a new query kills the previous one.
final class FzfRunner {
    private var current: Process?
    private let lock = NSLock()

    func cancel() {
        lock.lock()
        if let p = current, p.isRunning { p.terminate() }
        current = nil
        lock.unlock()
    }

    /// Blocking. Returns nil if cancelled or fzf could not be run.
    func run(query: String, matchPath: Bool = false, fzfPath: String, input: URL, limit: Int,
             isCancelled: @escaping () -> Bool) -> (results: [SearchResult], truncated: Bool)? {
        cancel()
        guard let inHandle = try? FileHandle(forReadingFrom: input) else { return nil }
        defer { try? inHandle.close() }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: fzfPath)
        // Match on the last two path components (≈ parent/filename) for Everything-like
        // results; path mode and queries containing "/" match against the whole path instead.
        var args = ["--filter", query, "--read0", "--print0", "--scheme=path"]
        if !matchPath && !query.contains("/") { args += ["--delimiter", "/", "--nth", "-2.."] }
        proc.arguments = args
        proc.standardInput = inHandle
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        lock.lock()
        do { try proc.run() } catch { lock.unlock(); return nil }
        current = proc
        lock.unlock()

        let out = pipe.fileHandleForReading
        var buf: [UInt8] = []
        var paths: [String] = []
        var truncated = false
        var done = false
        var cancelledEarly = false
        while !done {
            autoreleasepool {
                let chunk = out.availableData
                if chunk.isEmpty { done = true; return }
                if isCancelled() { proc.terminate(); cancelledEarly = true; done = true; return }
                buf.append(contentsOf: chunk)
                var start = 0
                for i in 0..<buf.count where buf[i] == 0 {
                    paths.append(String(decoding: buf[start..<i], as: UTF8.self))
                    start = i + 1
                    if paths.count >= limit { truncated = true; proc.terminate(); done = true; break }
                }
                buf.removeFirst(start)
            }
        }
        if cancelledEarly { return nil }
        proc.waitUntilExit()
        lock.lock(); if current === proc { current = nil }; lock.unlock()
        if isCancelled() { return nil }

        // The cache can lag behind the live index slightly; drop paths that no longer exist.
        var results: [SearchResult] = []
        results.reserveCapacity(paths.count)
        for var p in paths {
            let isDir = p.hasSuffix("/")
            if isDir { p.removeLast() }
            if access(p, F_OK) != 0 { continue }
            results.append(SearchResult(path: p, isDir: isDir))
        }
        return (results, truncated)
    }
}
