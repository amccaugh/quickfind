import Foundation

/// One indexed file or folder. Names live in shared byte blobs to keep memory low
/// (~1M entries ≈ 100 MB instead of several hundred with one String per path).
struct Entry {
    var nameOff: UInt32
    var lowerOff: UInt32
    var parent: UInt32      // index into `dirs`
    var selfDir: Int32      // index into `dirs` if this entry is a folder, else -1
    var nameLen: UInt16
    var lowerLen: UInt16
    var isDir: Bool
    var alive: Bool
    var downranked: Bool    // matches the user's downranked rules (Preferences → Ranking)
}

/// A folder's full path. Folders are stored once and shared by all their children.
/// The filesystem root "/" is stored as the empty path so that joining gives "/name".
struct DirRec {
    var pathOff: UInt32
    var lowerOff: UInt32
    var pathLen: UInt16
    var lowerLen: UInt16
    var entry: Int32        // the Entry for this folder, or -1 (e.g. for index roots)
    var contentsDownranked: Bool  // everything inside matches a downranked rule
    var alive: Bool
}

/// The in-memory file index. Not thread-safe: `IndexStore` serializes all access.
final class FileIndex {
    var names: [UInt8] = []
    var lowerNames: [UInt8] = []
    var dirPaths: [UInt8] = []
    var dirLower: [UInt8] = []
    var entries: [Entry] = []
    /// Modification time (seconds since 1970) and size in bytes, parallel to `entries`.
    var mtimes: [UInt32] = []
    var sizes: [UInt64] = []
    /// Whether bulkAdd should lstat each path (false when attributes come from the cache).
    var statOnAdd = true
    var dirs: [DirRec] = []
    var children: [[UInt32]] = []
    var dirLookup: [String: UInt32] = [:]
    private(set) var aliveCount = 0
    let roots: [String]
    private(set) var downrank: DownrankRules
    /// Cloud folders whose listing wasn't on this Mac at the last crawl (not looked inside).
    var cloudSkipped = 0

    private var lastParent: [UInt8] = []
    private var lastParentIdx: UInt32 = .max

    init(roots: [String], downrank: DownrankRules = .none) {
        self.roots = roots
        self.downrank = downrank
        for r in roots { _ = dirIndex(for: r == "/" ? "" : r) }
    }

    // MARK: - Bulk loading (fd output / cache file)

    /// Parses a buffer of NUL-separated paths in fd's format (folders end with "/").
    /// Returns the number of bytes consumed; a trailing partial path is left for the next call.
    func bulkAdd(_ buf: UnsafeBufferPointer<UInt8>) -> Int {
        guard let base = buf.baseAddress else { return 0 }
        var records: [(Int, Int)] = []
        var start = 0
        for i in 0..<buf.count where base[i] == 0 {
            if i > start { records.append((start, i - start)) }
            start = i + 1
        }
        guard !records.isEmpty else { return start }

        // lstat in parallel; every record is NUL-terminated in the buffer, so it's a C string.
        var attrs = [(UInt32, UInt64)](repeating: (0, 0), count: statOnAdd ? records.count : 0)
        if statOnAdd {
            let n = records.count
            let chunks = max(1, min(ProcessInfo.processInfo.activeProcessorCount * 2, n / 256))
            records.withUnsafeBufferPointer { recs in
                attrs.withUnsafeMutableBufferPointer { out in
                    DispatchQueue.concurrentPerform(iterations: chunks) { c in
                        var st = stat()
                        for r in (c * n / chunks)..<((c + 1) * n / chunks) {
                            let ptr = UnsafeRawPointer(base + recs[r].0).assumingMemoryBound(to: CChar.self)
                            if lstat(ptr, &st) == 0 {
                                out[r] = (UInt32(clamping: st.st_mtimespec.tv_sec), UInt64(max(0, st.st_size)))
                            }
                        }
                    }
                }
            }
        }
        for (k, (off, len)) in records.enumerated() {
            let a = statOnAdd ? attrs[k] : (0, 0)
            addRaw(base + off, len, mtime: a.0, size: a.1)
        }
        return start
    }

    private func addRaw(_ p: UnsafePointer<UInt8>, _ length: Int, mtime: UInt32, size: UInt64) {
        var len = length
        var isDir = false
        while len > 1 && p[len - 1] == UInt8(ascii: "/") { len -= 1; isDir = true }
        var slash = len - 1
        while slash >= 0 && p[slash] != UInt8(ascii: "/") { slash -= 1 }
        guard slash >= 0, slash < len - 1 else { return }

        // Consecutive paths usually share a parent; avoid a String + hash lookup for those.
        let parentIdx: UInt32
        if lastParentIdx != .max && lastParent.count == slash &&
            lastParent.withUnsafeBufferPointer({ memcmp($0.baseAddress!, p, slash) == 0 }) {
            parentIdx = lastParentIdx
        } else {
            let parentPath = String(decoding: UnsafeBufferPointer(start: p, count: slash), as: UTF8.self)
            parentIdx = dirIndex(for: parentPath)
            lastParent = Array(UnsafeBufferPointer(start: p, count: slash))
            lastParentIdx = parentIdx
        }
        let name = UnsafeBufferPointer(start: p + slash + 1, count: len - slash - 1)
        appendEntry(parent: parentIdx, name: name, isDir: isDir, mtime: mtime, size: isDir ? 0 : size,
                    fullPath: isDir ? String(decoding: UnsafeBufferPointer(start: p, count: len), as: UTF8.self) : nil)
    }

    // MARK: - Core mutation

    @discardableResult
    private func appendEntry(parent: UInt32, name: UnsafeBufferPointer<UInt8>, isDir: Bool,
                             mtime: UInt32, size: UInt64, fullPath: String?) -> Int {
        let nameOff = UInt32(names.count)
        names.append(contentsOf: name)
        let lowerOff = UInt32(lowerNames.count)
        let lowerLen = FileIndex.appendLowered(name, to: &lowerNames)
        var selfDir: Int32 = -1
        let idx = entries.count
        if isDir, let fullPath {
            let d = dirIndex(for: fullPath)
            dirs[Int(d)].entry = Int32(idx)
            selfDir = Int32(d)
        }
        let down = entryDownranked(parent: parent, lowerOff: Int(lowerOff), lowerLen: lowerLen,
                                   selfDir: selfDir)
        entries.append(Entry(nameOff: nameOff, lowerOff: lowerOff, parent: parent, selfDir: selfDir,
                             nameLen: UInt16(name.count), lowerLen: UInt16(lowerLen), isDir: isDir, alive: true,
                             downranked: down))
        mtimes.append(mtime)
        sizes.append(size)
        children[Int(parent)].append(UInt32(idx))
        aliveCount += 1
        return idx
    }

    /// Finds or creates the folder record for an absolute path ("" means "/").
    func dirIndex(for path: String) -> UInt32 {
        if let i = dirLookup[path] { return i }
        let utf8 = Array(path.utf8)
        let off = UInt32(dirPaths.count)
        dirPaths.append(contentsOf: utf8)
        let loff = UInt32(dirLower.count)
        let llen = utf8.withUnsafeBufferPointer { FileIndex.appendLowered($0, to: &dirLower) }
        let lowerPath = dirLower.withUnsafeBufferPointer {
            String(decoding: UnsafeBufferPointer(rebasing: $0[Int(loff)..<Int(loff) + llen]), as: UTF8.self)
        }
        let down = downrank.contentsDownranked(path: path, lowerPath: lowerPath)
        let i = UInt32(dirs.count)
        dirs.append(DirRec(pathOff: off, lowerOff: loff, pathLen: UInt16(utf8.count), lowerLen: UInt16(llen),
                           entry: -1, contentsDownranked: down, alive: true))
        children.append([])
        dirLookup[path] = i
        return i
    }

    /// An entry is downranked if its folder's contents are, if its own name matches an item
    /// rule, or if it is itself one of the downranked folders.
    private func entryDownranked(parent: UInt32, lowerOff: Int, lowerLen: Int, selfDir: Int32) -> Bool {
        if dirs[Int(parent)].contentsDownranked { return true }
        if !downrank.itemPatterns.isEmpty {
            let hit = lowerNames.withUnsafeBufferPointer { lb -> Bool in
                let name = UnsafeBufferPointer(rebasing: lb[lowerOff..<lowerOff + lowerLen])
                return downrank.itemPatterns.contains { $0.matches(name) }
            }
            if hit { return true }
        }
        if selfDir >= 0 && !downrank.folders.isEmpty {
            let p = dirPath(Int(selfDir))
            if downrank.folders.contains(p) && !downrank.exemptFolders.contains(where: { Config.isUnder(p, $0) }) {
                return true
            }
        }
        return false
    }

    /// Re-applies changed downrank rules to every folder and entry, without a rescan.
    func applyDownrank(_ rules: DownrankRules) {
        downrank = rules
        for d in 0..<dirs.count where dirs[d].alive {
            let lower = dirLower.withUnsafeBufferPointer {
                String(decoding: UnsafeBufferPointer(rebasing: $0[Int(dirs[d].lowerOff)..<Int(dirs[d].lowerOff) + Int(dirs[d].lowerLen)]), as: UTF8.self)
            }
            dirs[d].contentsDownranked = rules.contentsDownranked(path: dirPath(d), lowerPath: lower)
        }
        for i in 0..<entries.count where entries[i].alive {
            let e = entries[i]
            entries[i].downranked = entryDownranked(parent: e.parent, lowerOff: Int(e.lowerOff),
                                                    lowerLen: Int(e.lowerLen), selfDir: e.selfDir)
        }
    }

    /// Lowercases for case-insensitive matching. ASCII is done byte-wise; anything else is
    /// lowercased and NFC-normalized so typed "é" matches decomposed filenames too.
    static func appendLowered(_ s: UnsafeBufferPointer<UInt8>, to out: inout [UInt8]) -> Int {
        var ascii = true
        for b in s where b >= 0x80 { ascii = false; break }
        if ascii {
            for b in s { out.append((b >= 65 && b <= 90) ? b + 32 : b) }
            return s.count
        }
        let lowered = Array(normalizeForMatch(String(decoding: s, as: UTF8.self)).utf8)
        out.append(contentsOf: lowered)
        return lowered.count
    }

    static func normalizeForMatch(_ s: String) -> String {
        s.lowercased().precomposedStringWithCanonicalMapping
    }

    // MARK: - Live updates (FSEvents)

    private func split(_ path: String) -> (parent: String, name: String)? {
        guard let slash = path.lastIndex(of: "/") else { return nil }
        let parent = String(path[path.startIndex..<slash])
        let name = String(path[path.index(after: slash)...])
        return name.isEmpty ? nil : (parent, name)
    }

    private func isRoot(_ path: String) -> Bool {
        roots.contains(path) || (path.isEmpty && roots.contains("/"))
    }

    private func findChild(dir: UInt32, name: [UInt8]) -> Int? {
        names.withUnsafeBufferPointer { nb in
            for c in children[Int(dir)] {
                let e = entries[Int(c)]
                if e.alive && Int(e.nameLen) == name.count &&
                    memcmp(nb.baseAddress! + Int(e.nameOff), name, name.count) == 0 {
                    return Int(c)
                }
            }
            return nil
        }
    }

    /// Returns the entry index for an absolute path, if indexed.
    func lookup(_ path: String) -> Int? {
        guard let (parent, name) = split(path), let d = dirLookup[parent], dirs[Int(d)].alive else { return nil }
        return findChild(dir: d, name: Array(name.utf8))
    }

    /// Adds a path (and any missing parent folders). Returns true if something changed.
    @discardableResult
    func insert(_ path: String, isDir: Bool, mtime: UInt32 = 0, size: UInt64 = 0) -> Bool {
        if isRoot(path) { return false }
        guard let (parent, name) = split(path) else { return false }
        var changed = false
        if !isRoot(parent) {
            if let d = dirLookup[parent], dirs[Int(d)].entry >= 0, entries[Int(dirs[Int(d)].entry)].alive {
                // parent present
            } else {
                changed = insert(parent, isDir: true) || changed
            }
        }
        let pd = dirIndex(for: parent)
        let nameBytes = Array(name.utf8)
        if let existing = findChild(dir: pd, name: nameBytes) {
            if entries[existing].isDir == isDir {
                // Already indexed: just refresh its attributes (e.g. the file was modified).
                let sz = isDir ? 0 : size
                if mtime != 0 && (mtimes[existing] != mtime || sizes[existing] != sz) {
                    mtimes[existing] = mtime
                    sizes[existing] = sz
                    return true
                }
                return changed
            }
            remove(path)
        }
        nameBytes.withUnsafeBufferPointer {
            _ = appendEntry(parent: pd, name: $0, isDir: isDir, mtime: mtime, size: isDir ? 0 : size,
                            fullPath: isDir ? path : nil)
        }
        return true
    }

    /// Removes a path and, for folders, everything under it. Returns true if something changed.
    @discardableResult
    func remove(_ path: String) -> Bool {
        guard let idx = lookup(path) else { return false }
        let parent = entries[idx].parent
        if let pos = children[Int(parent)].firstIndex(of: UInt32(idx)) {
            children[Int(parent)].swapAt(pos, children[Int(parent)].count - 1)
            children[Int(parent)].removeLast()
        }
        kill(entry: idx, path: path)
        return true
    }

    private func kill(entry idx: Int, path: String) {
        guard entries[idx].alive else { return }
        entries[idx].alive = false
        aliveCount -= 1
        let sd = entries[idx].selfDir
        guard sd >= 0 else { return }
        let d = Int(sd)
        for c in children[d] {
            let ci = Int(c)
            kill(entry: ci, path: path + "/" + name(of: ci))
        }
        children[d] = []
        dirs[d].alive = false
        if dirLookup[path] == UInt32(d) { dirLookup.removeValue(forKey: path) }
    }

    /// Number of live entries below a folder record.
    func countDescendants(of d: Int) -> Int {
        var n = 0
        var stack = [d]
        while let cur = stack.popLast() {
            for c in children[cur] where entries[Int(c)].alive {
                n += 1
                let sd = entries[Int(c)].selfDir
                if sd >= 0 { stack.append(Int(sd)) }
            }
        }
        return n
    }

    /// Removes everything below a folder but keeps the folder itself (used before re-crawling it).
    func clearContents(of path: String) {
        guard let d = dirLookup[path] else { return }
        for c in children[Int(d)] {
            kill(entry: Int(c), path: path + "/" + name(of: Int(c)))
        }
        children[Int(d)] = []
    }

    // MARK: - Accessors

    func name(of idx: Int) -> String {
        let e = entries[idx]
        return names.withUnsafeBufferPointer {
            String(decoding: UnsafeBufferPointer(start: $0.baseAddress! + Int(e.nameOff), count: Int(e.nameLen)), as: UTF8.self)
        }
    }

    func dirPath(_ d: Int) -> String {
        let r = dirs[d]
        return dirPaths.withUnsafeBufferPointer {
            String(decoding: UnsafeBufferPointer(start: $0.baseAddress! + Int(r.pathOff), count: Int(r.pathLen)), as: UTF8.self)
        }
    }

    func path(of idx: Int) -> String {
        dirPath(Int(entries[idx].parent)) + "/" + name(of: idx)
    }

    /// Folder shown in the UI ("/" for items directly under the filesystem root).
    func folder(of idx: Int) -> String {
        let p = dirPath(Int(entries[idx].parent))
        return p.isEmpty ? "/" : p
    }

    /// Pre-sizes the big arrays so bulk loading doesn't repeatedly regrow (and leave freed
    /// buffers behind in malloc's large-allocation cache).
    func reserve(entries n: Int, nameBytes: Int, dirBytes: Int) {
        entries.reserveCapacity(n)
        mtimes.reserveCapacity(n)
        sizes.reserveCapacity(n)
        names.reserveCapacity(nameBytes)
        lowerNames.reserveCapacity(nameBytes + nameBytes / 50)
        dirPaths.reserveCapacity(dirBytes)
        dirLower.reserveCapacity(dirBytes + dirBytes / 50)
    }

    /// Size hint for rebuilding an index of similar size.
    var sizeHint: (entries: Int, nameBytes: Int, dirBytes: Int) {
        (entries.count + entries.count / 20, names.count + names.count / 20, dirPaths.count + dirPaths.count / 20)
    }

    /// Drops spare capacity from arrays that ended up much larger than needed.
    func compact() {
        func exact<T>(_ a: inout [T]) {
            if a.capacity > a.count + a.count / 5 + 65536 { a = a.withUnsafeBufferPointer { Array($0) } }
        }
        exact(&names); exact(&lowerNames); exact(&dirPaths); exact(&dirLower); exact(&entries); exact(&dirs)
        exact(&mtimes); exact(&sizes)
        lastParent = []
    }

    // MARK: - Cache

    /// Attributes of all live entries, in the same order as `serialized()`:
    /// [count: UInt64][mtime: UInt32 × count][size: UInt64 × count].
    func serializedAttrs() -> Data {
        var m: [UInt32] = []
        var sz: [UInt64] = []
        m.reserveCapacity(aliveCount)
        sz.reserveCapacity(aliveCount)
        for i in 0..<entries.count where entries[i].alive {
            m.append(mtimes[i])
            sz.append(sizes[i])
        }
        var out = Data()
        var count = UInt64(m.count)
        out.append(Data(bytes: &count, count: 8))
        m.withUnsafeBytes { out.append(contentsOf: $0) }
        sz.withUnsafeBytes { out.append(contentsOf: $0) }
        return out
    }

    /// Loads attributes written by `serializedAttrs()` into a freshly loaded index.
    /// Returns false if they don't line up with the entries.
    func loadAttrs(_ data: Data) -> Bool {
        guard data.count >= 8 else { return false }
        let count = data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        guard Int(count) == entries.count, data.count == 8 + Int(count) * 12 else { return false }
        data.withUnsafeBytes { raw in
            let n = Int(count)
            mtimes = (0..<n).map { raw.loadUnaligned(fromByteOffset: 8 + $0 * 4, as: UInt32.self) }
            sizes = (0..<n).map { raw.loadUnaligned(fromByteOffset: 8 + n * 4 + $0 * 8, as: UInt64.self) }
        }
        return true
    }

    /// Serializes all live paths in fd's format: NUL-separated, folders with a trailing "/".
    /// This file is also what fzf reads in fuzzy mode.
    func serialized() -> Data {
        var out = Data(capacity: names.count + dirPaths.count + aliveCount * 48)
        let slash = UInt8(ascii: "/")
        var tmp = [UInt8](repeating: 0, count: 8192)
        dirPaths.withUnsafeBufferPointer { dp in
            names.withUnsafeBufferPointer { nb in
                tmp.withUnsafeMutableBufferPointer { t in
                    for e in entries where e.alive {
                        let d = dirs[Int(e.parent)]
                        let dl = Int(d.pathLen), nl = Int(e.nameLen)
                        var len = 0
                        memcpy(t.baseAddress!, dp.baseAddress! + Int(d.pathOff), dl); len += dl
                        t[len] = slash; len += 1
                        memcpy(t.baseAddress! + len, nb.baseAddress! + Int(e.nameOff), nl); len += nl
                        if e.isDir { t[len] = slash; len += 1 }
                        t[len] = 0; len += 1
                        out.append(t.baseAddress!, count: len)
                    }
                }
            }
        }
        return out
    }
}
