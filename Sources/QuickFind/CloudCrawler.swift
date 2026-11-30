import Foundation

/// Crawls cloud-drive folders (Google Drive, Dropbox, OneDrive, iCloud Drive…) without ever
/// making macOS download anything.
///
/// File Provider folders can be "dataless": their listing (or a file's contents) lives only in
/// the cloud until something asks for it, and asking makes `fileproviderd` fetch it. A normal
/// crawler (like fd) asks for everything, which can keep fileproviderd and Finder busy for a
/// long time. This crawler only reads what is already on this Mac:
/// - the whole process refuses materialization (`disableMaterialization()`, called at launch),
/// - and folders flagged `SF_DATALESS` are indexed as entries but not looked inside.
///
/// A *deep* crawl re-enables materialization for its own thread only and fetches missing
/// folder listings at a limited rate. It never reads file contents.
enum CloudCrawler {
    private static let SF_DATALESS: UInt32 = 0x4000_0000

    struct Result {
        var buffer: [UInt8] = []     // NUL-separated paths in fd's format (folders end with "/")
        var entries = 0
        var skippedDataless = 0      // folders whose listing isn't on this Mac (not looked inside)
        var fetchedListings = 0      // deep crawl only
        var cancelled = false
    }

    /// Makes every file-system call in this process fail instead of downloading a dataless
    /// file or folder listing. Opening files and Quick Look happen in other processes, so
    /// they are unaffected.
    @discardableResult
    static func disableMaterialization() -> Bool {
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS,
                       IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
    }

    static var materializationDisabled: Bool {
        getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS)
            == IOPOL_MATERIALIZE_DATALESS_FILES_OFF
    }

    /// Crawls `folders` (canonical paths). Blocking; call on a background thread.
    /// `maxListingsPerSecond` paces deep crawls so fileproviderd isn't flooded.
    static func crawl(folders: [String], excluder: ExcludeMatcher, deep: Bool = false,
                      maxListingsPerSecond: Double = 20,
                      cancelled: () -> Bool = { false }, progress: ((Int) -> Void)? = nil) -> Result {
        var result = Result()
        // Low priority, throttled disk I/O for this thread.
        setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE)
        if deep {
            setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
                           IOPOL_MATERIALIZE_DATALESS_FILES_ON)
        }
        defer {
            if deep {
                setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
                               IOPOL_MATERIALIZE_DATALESS_FILES_DEFAULT)
            }
        }
        var lastFetch = Date.distantPast
        var lastReport = 0
        var st = stat()
        let slash = UInt8(ascii: "/")

        func append(_ path: String, isDir: Bool) {
            result.buffer.append(contentsOf: path.utf8)
            if isDir { result.buffer.append(slash) }
            result.buffer.append(0)
            result.entries += 1
        }

        for folder in folders {
            var stack: [String] = [folder]
            while let dir = stack.popLast() {
                if cancelled() { result.cancelled = true; return result }
                guard let d = opendir(dir) else { continue }
                while let e = readdir(d) {
                    let name = withUnsafeBytes(of: e.pointee.d_name) {
                        String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
                    }
                    if name == "." || name == ".." { continue }
                    let path = dir == "/" ? "/" + name : dir + "/" + name
                    if excluder.isExcluded(path) { continue }
                    guard lstat(path, &st) == 0 else { continue }
                    let isDir = (st.st_mode & S_IFMT) == S_IFDIR
                    append(path, isDir: isDir)
                    guard isDir else { continue }
                    if st.st_flags & SF_DATALESS == 0 {
                        stack.append(path)
                    } else if deep {
                        // Pace listing fetches.
                        let wait = 1 / maxListingsPerSecond - Date().timeIntervalSince(lastFetch)
                        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                        lastFetch = Date()
                        result.fetchedListings += 1
                        stack.append(path)
                    } else {
                        result.skippedDataless += 1
                    }
                }
                closedir(d)
                if let progress, result.entries - lastReport > 20_000 {
                    lastReport = result.entries
                    progress(result.entries)
                }
            }
        }
        return result
    }
}
