import Foundation

/// User configuration, stored as JSON at ~/.config/quickfind/config.json and edited in
/// the Preferences window. Every rule that affects what is indexed, hidden or ranked lower
/// lives here, so it is visible and editable.
struct Config: Codable, Equatable {
    // Indexing (changing these requires a rescan)
    var roots: [String]
    /// Folders never indexed (absolute or ~ paths).
    var excludedFolders: [String]
    /// Names never indexed, matched against every path component (globs).
    var excludedNames: [String]
    var includeHidden: Bool
    /// When false, files listed in .gitignore are still indexed (fd --no-ignore).
    var respectGitignore: Bool

    // Ranking (applied live, no rescan)
    /// Folders whose contents (and the folder itself) are deliberately ranked lower.
    var downrankedFolders: [String]
    /// Names ranked lower, matched against every path component. A trailing "/" means
    /// only the folder's contents ("*.app/" keeps apps themselves ranked normally).
    var downrankedNames: [String]
    var downrankInRelevance: Bool
    var downrankInDateSizeSorts: Bool
    var hideDownrankedWhenEmpty: Bool
    var hideFoldersWhenEmpty: Bool

    // Cloud folders: indexed without ever downloading anything, rescanned on a schedule
    // and watched for changes in between.
    var cloudFolders: [String] = Config.defaultCloudFolders
    /// "interval", "daily" or "manual"
    var cloudRescanMode: String = "interval"
    var cloudRescanEvery: Int = 6
    /// "minutes", "hours" or "days"
    var cloudRescanUnit: String = "hours"

    /// Seconds between interval rescans (at least 5 minutes).
    var cloudRescanInterval: TimeInterval {
        let unit: TimeInterval = cloudRescanUnit == "minutes" ? 60 : cloudRescanUnit == "days" ? 86_400 : 3_600
        return max(300, TimeInterval(max(1, cloudRescanEvery)) * unit)
    }
    /// "HH:MM", used in daily mode
    var cloudRescanTime: String = "03:00"
    var cloudRescanOnlyOnPower: Bool = true
    /// Every cloud rescan also fetches folder listings that aren't on this Mac (never file contents).
    var cloudDeepScan: Bool = false
    /// Downranked *folders* (e.g. ~/Library) don't apply inside cloud folders.
    var cloudIgnoresDownrankedFolders: Bool = true

    /// On battery, file-system changes are applied in batches this many seconds apart.
    var batteryUpdateSeconds: Int = 10

    static let defaultCloudFolders = ["~/Library/CloudStorage", "~/Library/Mobile Documents"]

    // General
    var hotkey: String
    var maxResults: Int
    var fdPath: String?
    var fzfPath: String?

    static let defaults = Config(
        roots: ["~", "/Applications"],
        excludedFolders: [
            "~/Library/Caches", "~/Library/Containers", "~/Library/Group Containers",
            "~/Library/Logs", "~/Library/Metadata",
            // Cloud drives (Google Drive, Dropbox, OneDrive, iCloud): crawling these forces the
            // File Provider to enumerate every remote folder, which burns CPU system-wide.
            "~/Library/CloudStorage", "~/Library/Mobile Documents",
        ],
        excludedNames: [".git", "node_modules", "__pycache__", ".DS_Store", ".Trash", ".cache", "*.photoslibrary"],
        includeHidden: true,
        respectGitignore: false,
        downrankedFolders: ["~/Library", "/System", "/private"],
        downrankedNames: [".*", "*.app/", "site-packages", "node_modules"],
        downrankInRelevance: true,
        downrankInDateSizeSorts: true,
        hideDownrankedWhenEmpty: true,
        hideFoldersWhenEmpty: true,
        hotkey: "ctrl+alt+space",
        maxResults: 1000,
        fdPath: nil,
        fzfPath: nil
    )

    enum CodingKeys: String, CodingKey {
        case roots, excludedFolders, excludedNames, includeHidden, respectGitignore
        case downrankedFolders, downrankedNames, downrankInRelevance, downrankInDateSizeSorts
        case hideDownrankedWhenEmpty, hideFoldersWhenEmpty
        case hotkey, maxResults, fdPath, fzfPath
        case cloudFolders, cloudRescanMode, cloudRescanEvery, cloudRescanUnit, cloudRescanTime, cloudRescanOnlyOnPower
        case cloudRescanHours   // legacy (hours only)
        case cloudDeepScan, cloudIgnoresDownrankedFolders, batteryUpdateSeconds
        // Legacy keys, read for migration only.
        case excludes, recentFilesOnly
    }

    init(roots: [String], excludedFolders: [String], excludedNames: [String], includeHidden: Bool,
         respectGitignore: Bool, downrankedFolders: [String], downrankedNames: [String],
         downrankInRelevance: Bool, downrankInDateSizeSorts: Bool, hideDownrankedWhenEmpty: Bool,
         hideFoldersWhenEmpty: Bool, hotkey: String, maxResults: Int, fdPath: String?, fzfPath: String?) {
        self.roots = roots; self.excludedFolders = excludedFolders; self.excludedNames = excludedNames
        self.includeHidden = includeHidden; self.respectGitignore = respectGitignore
        self.downrankedFolders = downrankedFolders; self.downrankedNames = downrankedNames
        self.downrankInRelevance = downrankInRelevance; self.downrankInDateSizeSorts = downrankInDateSizeSorts
        self.hideDownrankedWhenEmpty = hideDownrankedWhenEmpty; self.hideFoldersWhenEmpty = hideFoldersWhenEmpty
        self.hotkey = hotkey; self.maxResults = maxResults; self.fdPath = fdPath; self.fzfPath = fzfPath
    }

    /// Missing keys fall back to defaults so older/partial config files keep working.
    /// The old single `excludes` list is split: entries containing "/" were relative to the
    /// roots (in practice ~), so they become ~/… folders; the rest become names.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config.defaults
        roots = try c.decodeIfPresent([String].self, forKey: .roots) ?? d.roots
        if let legacy = try c.decodeIfPresent([String].self, forKey: .excludes),
           !c.contains(.excludedFolders) && !c.contains(.excludedNames) {
            var folders: [String] = [], names: [String] = []
            for raw in legacy {
                var p = raw
                while p.hasSuffix("/") { p.removeLast() }
                while p.hasPrefix("/") { p.removeFirst() }
                if p.isEmpty { continue }
                if p.contains("/") { folders.append("~/" + p) } else { names.append(p) }
            }
            excludedFolders = folders
            excludedNames = names
        } else {
            excludedFolders = try c.decodeIfPresent([String].self, forKey: .excludedFolders) ?? d.excludedFolders
            excludedNames = try c.decodeIfPresent([String].self, forKey: .excludedNames) ?? d.excludedNames
        }
        includeHidden = try c.decodeIfPresent(Bool.self, forKey: .includeHidden) ?? d.includeHidden
        respectGitignore = try c.decodeIfPresent(Bool.self, forKey: .respectGitignore) ?? d.respectGitignore
        downrankedFolders = try c.decodeIfPresent([String].self, forKey: .downrankedFolders) ?? d.downrankedFolders
        downrankedNames = try c.decodeIfPresent([String].self, forKey: .downrankedNames) ?? d.downrankedNames
        downrankInRelevance = try c.decodeIfPresent(Bool.self, forKey: .downrankInRelevance) ?? d.downrankInRelevance
        downrankInDateSizeSorts = try c.decodeIfPresent(Bool.self, forKey: .downrankInDateSizeSorts) ?? d.downrankInDateSizeSorts
        let legacyRecent = try c.decodeIfPresent(Bool.self, forKey: .recentFilesOnly)
        hideDownrankedWhenEmpty = try c.decodeIfPresent(Bool.self, forKey: .hideDownrankedWhenEmpty)
            ?? legacyRecent ?? d.hideDownrankedWhenEmpty
        hideFoldersWhenEmpty = try c.decodeIfPresent(Bool.self, forKey: .hideFoldersWhenEmpty)
            ?? legacyRecent ?? d.hideFoldersWhenEmpty
        hotkey = try c.decodeIfPresent(String.self, forKey: .hotkey) ?? d.hotkey
        maxResults = try c.decodeIfPresent(Int.self, forKey: .maxResults) ?? d.maxResults
        fdPath = try c.decodeIfPresent(String.self, forKey: .fdPath)
        fzfPath = try c.decodeIfPresent(String.self, forKey: .fzfPath)
        if let cloud = try c.decodeIfPresent([String].self, forKey: .cloudFolders) {
            cloudFolders = cloud
        } else {
            // Before cloud support, cloud drives were simply excluded; index them again now.
            let old = Set(Config.defaultCloudFolders.map(Config.canonicalPath))
            excludedFolders.removeAll { old.contains(Config.canonicalPath($0)) }
            cloudFolders = Config.defaultCloudFolders
        }
        cloudRescanMode = try c.decodeIfPresent(String.self, forKey: .cloudRescanMode) ?? "interval"
        if let every = try c.decodeIfPresent(Int.self, forKey: .cloudRescanEvery) {
            cloudRescanEvery = max(1, every)
            cloudRescanUnit = try c.decodeIfPresent(String.self, forKey: .cloudRescanUnit) ?? "hours"
        } else {
            cloudRescanEvery = max(1, try c.decodeIfPresent(Int.self, forKey: .cloudRescanHours) ?? 6)
            cloudRescanUnit = "hours"
        }
        if !["minutes", "hours", "days"].contains(cloudRescanUnit) { cloudRescanUnit = "hours" }
        cloudRescanTime = try c.decodeIfPresent(String.self, forKey: .cloudRescanTime) ?? "03:00"
        cloudRescanOnlyOnPower = try c.decodeIfPresent(Bool.self, forKey: .cloudRescanOnlyOnPower) ?? true
        cloudDeepScan = try c.decodeIfPresent(Bool.self, forKey: .cloudDeepScan) ?? false
        cloudIgnoresDownrankedFolders = try c.decodeIfPresent(Bool.self, forKey: .cloudIgnoresDownrankedFolders) ?? true
        batteryUpdateSeconds = max(1, try c.decodeIfPresent(Int.self, forKey: .batteryUpdateSeconds) ?? 10)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(roots, forKey: .roots)
        try c.encode(excludedFolders, forKey: .excludedFolders)
        try c.encode(excludedNames, forKey: .excludedNames)
        try c.encode(includeHidden, forKey: .includeHidden)
        try c.encode(respectGitignore, forKey: .respectGitignore)
        try c.encode(downrankedFolders, forKey: .downrankedFolders)
        try c.encode(downrankedNames, forKey: .downrankedNames)
        try c.encode(downrankInRelevance, forKey: .downrankInRelevance)
        try c.encode(downrankInDateSizeSorts, forKey: .downrankInDateSizeSorts)
        try c.encode(hideDownrankedWhenEmpty, forKey: .hideDownrankedWhenEmpty)
        try c.encode(hideFoldersWhenEmpty, forKey: .hideFoldersWhenEmpty)
        try c.encode(hotkey, forKey: .hotkey)
        try c.encode(maxResults, forKey: .maxResults)
        try c.encodeIfPresent(fdPath, forKey: .fdPath)
        try c.encodeIfPresent(fzfPath, forKey: .fzfPath)
        try c.encode(cloudFolders, forKey: .cloudFolders)
        try c.encode(cloudRescanMode, forKey: .cloudRescanMode)
        try c.encode(cloudRescanEvery, forKey: .cloudRescanEvery)
        try c.encode(cloudRescanUnit, forKey: .cloudRescanUnit)
        try c.encode(cloudRescanTime, forKey: .cloudRescanTime)
        try c.encode(cloudRescanOnlyOnPower, forKey: .cloudRescanOnlyOnPower)
        try c.encode(cloudDeepScan, forKey: .cloudDeepScan)
        try c.encode(cloudIgnoresDownrankedFolders, forKey: .cloudIgnoresDownrankedFolders)
        try c.encode(batteryUpdateSeconds, forKey: .batteryUpdateSeconds)
    }

    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/quickfind", isDirectory: true)
    }
    static var fileURL: URL { directory.appendingPathComponent("config.json") }

    /// Loads the config, writing the defaults on first run. Returns the error text if the file is invalid.
    static func load() -> (Config, String?) {
        let url = fileURL
        if let data = try? Data(contentsOf: url) {
            do {
                return (try JSONDecoder().decode(Config.self, from: data), nil)
            } catch {
                return (defaults, "Could not parse \(url.path): \(error.localizedDescription). Using defaults.")
            }
        }
        defaults.save()
        return (defaults, nil)
    }

    func save() {
        try? FileManager.default.createDirectory(at: Config.directory, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? enc.encode(self) { try? data.write(to: Config.fileURL, options: .atomic) }
    }

    /// Tilde-expanded, canonical (symlinks resolved, /tmp → /private/tmp, so paths match
    /// FSEvents and fd output) and without a trailing slash. Non-existent paths are only expanded.
    static func canonicalPath(_ raw: String) -> String {
        var p = (raw.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
        if let real = realpath(p, nil) { p = String(cString: real); free(real) }
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Absolute, tilde-expanded roots without trailing slashes, de-duplicated, existing only.
    var expandedRoots: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for r in roots {
            let p = Config.canonicalPath(r)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { continue }
            if seen.insert(p).inserted { out.append(p) }
        }
        // Drop roots nested inside other roots to avoid duplicate entries.
        return out.filter { r in !out.contains { o in o != r && (o == "/" || r.hasPrefix(o + "/")) } }
    }

    var resolvedFd: String? { Config.findTool("fd", override: fdPath) }
    var resolvedFzf: String? { Config.findTool("fzf", override: fzfPath) }

    /// GUI apps get a minimal PATH, so look in the usual Homebrew locations first.
    static func findTool(_ name: String, override: String?) -> String? {
        var candidates: [String] = []
        if let o = override, !o.isEmpty { candidates.append((o as NSString).expandingTildeInPath) }
        candidates += ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "/opt/local/bin/\(name)"]
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        candidates += path.split(separator: ":").map { "\($0)/\(name)" }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Identity of what gets indexed; the on-disk cache is only reused if this matches.
    var indexFingerprint: String {
        [expandedRoots.joined(separator: "|"), expandedExcludedFolders.joined(separator: "|"),
         excludedNames.joined(separator: "|"), "\(includeHidden)", "\(respectGitignore)",
         expandedCloudFolders.joined(separator: "|")].joined(separator: "#")
    }

    /// Cloud folders that exist, canonical, de-duplicated, and not nested in each other.
    var expandedCloudFolders: [String] {
        var seen = Set<String>(), out: [String] = []
        for raw in cloudFolders where !raw.trimmingCharacters(in: .whitespaces).isEmpty {
            let p = Config.canonicalPath(raw)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { continue }
            if seen.insert(p).inserted { out.append(p) }
        }
        return out.filter { r in !out.contains { o in o != r && r.hasPrefix(o + "/") } }
    }

    /// Everything that is indexed: the scanned folders plus cloud folders outside them.
    var allRoots: [String] {
        let roots = expandedRoots
        let extra = expandedCloudFolders.filter { c in !roots.contains { $0 == "/" || c == $0 || c.hasPrefix($0 + "/") } }
        return roots + extra
    }

    static func isUnder(_ path: String, _ folder: String) -> Bool {
        path == folder || path.hasPrefix(folder + "/")
    }

    var expandedExcludedFolders: [String] {
        excludedFolders.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(Config.canonicalPath)
    }
}

/// Decides whether a path is excluded from the index; used to filter live FSEvents and
/// subtree crawls the same way fd's --exclude arguments filter full crawls.
struct ExcludeMatcher {
    let roots: [String]
    let folders: [String]
    let names: [NamePattern]
    let includeHidden: Bool

    init(config: Config) {
        roots = config.allRoots
        folders = config.expandedExcludedFolders
        names = config.excludedNames.compactMap(NamePattern.init)
        includeHidden = config.includeHidden
    }

    /// Excluded folders that exist inside the roots; FSEvents can skip these entirely (max 8).
    var watcherExclusions: [String] {
        Array(folders.filter { f in root(for: f) != nil && FileManager.default.fileExists(atPath: f) }.prefix(8))
    }

    func root(for path: String) -> String? {
        roots.first { $0 == "/" ? path.hasPrefix("/") : (path == $0 || path.hasPrefix($0 + "/")) }
    }

    /// True if the path is outside every root, under an excluded folder, or has a component
    /// matching an excluded name.
    func isExcluded(_ path: String) -> Bool {
        guard let root = root(for: path) else { return true }
        if path == root { return false }
        for f in folders where path == f || path.hasPrefix(f + "/") { return true }
        let rel = root == "/" ? String(path.dropFirst()) : String(path.dropFirst(root.count + 1))
        for c in rel.split(separator: "/", omittingEmptySubsequences: true) {
            if !includeHidden && c.hasPrefix(".") { return true }
            let lower = c.lowercased()
            for n in names where n.matches(lower) { return true }
        }
        return false
    }
}

/// A case-insensitive file-name glob, with fast paths for the common shapes
/// ("name", ".*" prefix, "*.ext" suffix).
struct NamePattern {
    enum Kind { case exact, prefix, suffix, glob }
    let kind: Kind
    let text: String          // lowercased; for prefix/suffix, without the "*"
    let bytes: [UInt8]

    init?(_ raw: String) {
        let p = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if p.isEmpty { return nil }
        let wild = p.filter { "*?[".contains($0) }
        if wild.isEmpty {
            kind = .exact; text = p
        } else if wild == "*" && p.hasSuffix("*") {
            kind = .prefix; text = String(p.dropLast())
        } else if wild == "*" && p.hasPrefix("*") {
            kind = .suffix; text = String(p.dropFirst())
        } else {
            kind = .glob; text = p
        }
        bytes = Array(text.utf8)
    }

    /// `name` must already be lowercased (see FileIndex.normalizeForMatch).
    func matches(_ name: String) -> Bool {
        switch kind {
        case .exact: return name == text
        case .prefix: return name.hasPrefix(text)
        case .suffix: return name.hasSuffix(text)
        case .glob: return fnmatch(text, name, 0) == 0
        }
    }

    /// Byte version for the hot path; `name` is lowercased UTF-8.
    func matches(_ name: UnsafeBufferPointer<UInt8>) -> Bool {
        let n = name.count, t = bytes.count
        switch kind {
        case .exact: return n == t && memcmp(name.baseAddress!, bytes, t) == 0
        case .prefix: return n >= t && memcmp(name.baseAddress!, bytes, t) == 0
        case .suffix: return n >= t && memcmp(name.baseAddress! + (n - t), bytes, t) == 0
        case .glob: return fnmatch(text, String(decoding: name, as: UTF8.self), 0) == 0
        }
    }
}

/// The user's "downranked" rules: items that stay indexed and searchable but are
/// deliberately ranked lower (and optionally hidden from the empty-search list).
struct DownrankRules {
    let folders: [String]              // canonical absolute paths
    let itemPatterns: [NamePattern]    // the matching item and everything inside it
    let contentsPatterns: [NamePattern] // trailing "/": only what's inside the matching folder
    /// Downranked *folders* don't apply under these (cloud folders, if that option is on).
    let exemptFolders: [String]

    static let none = DownrankRules(folders: [], itemPatterns: [], contentsPatterns: [], exemptFolders: [])

    init(folders: [String], itemPatterns: [NamePattern], contentsPatterns: [NamePattern], exemptFolders: [String] = []) {
        self.folders = folders; self.itemPatterns = itemPatterns; self.contentsPatterns = contentsPatterns
        self.exemptFolders = exemptFolders
    }

    /// Whether a downranked-folder rule applies to `path` (not exempt).
    private func folderRuleApplies(_ path: String) -> String? {
        if exemptFolders.contains(where: { Config.isUnder(path, $0) }) { return nil }
        return folders.first { $0 == "/" || Config.isUnder(path, $0) }
    }

    init(config: Config) {
        folders = config.downrankedFolders.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map(Config.canonicalPath)
        var items: [NamePattern] = [], contents: [NamePattern] = []
        for raw in config.downrankedNames {
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.hasSuffix("/") {
                if let p = NamePattern(String(t.dropLast())) { contents.append(p) }
            } else if let p = NamePattern(t) {
                items.append(p)
            }
        }
        itemPatterns = items
        contentsPatterns = contents
        exemptFolders = config.cloudIgnoresDownrankedFolders ? config.expandedCloudFolders : []
    }

    /// Whether everything inside this folder is downranked. `path` is the folder's real
    /// path ("" for "/"); `lowerPath` is its lowercased form.
    func contentsDownranked(path: String, lowerPath: String) -> Bool {
        if folderRuleApplies(path) != nil { return true }
        if itemPatterns.isEmpty && contentsPatterns.isEmpty { return false }
        for c in lowerPath.split(separator: "/", omittingEmptySubsequences: true) {
            let s = String(c)
            for p in itemPatterns where p.matches(s) { return true }
            for p in contentsPatterns where p.matches(s) { return true }
        }
        return false
    }

    /// Why a path is downranked, for tooltips. nil if it isn't.
    func reason(for path: String, isDir: Bool) -> String? {
        if let f = folderRuleApplies(path) {
            return "inside " + (f as NSString).abbreviatingWithTildeInPath
        }
        let comps = path.split(separator: "/", omittingEmptySubsequences: true).map { $0.lowercased() }
        for (i, c) in comps.enumerated() {
            if let p = itemPatterns.first(where: { $0.matches(c) }) {
                return "matches “\(p.kind == .prefix ? p.text + "*" : p.kind == .suffix ? "*" + p.text : p.text)”"
            }
            if i < comps.count - 1, let p = contentsPatterns.first(where: { $0.matches(c) }) {
                return "inside a folder matching “\(p.kind == .suffix ? "*" + p.text : p.text)/”"
            }
        }
        return nil
    }
}
