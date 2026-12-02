import AppKit

/// Exercises the real IndexStore + FSEvents pipeline against a scratch folder:
///   QF_CACHE_DIR=/tmp/x QuickFind --selftest /path/to/empty/scratch/dir
enum SelfTest {
    static var failures = 0

    static func run(dir: String) -> Never {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let root: String = { let r = realpath(dir, nil)!; defer { free(r) }; return String(cString: r) }()
        try? fm.createDirectory(atPath: root + "/initial/deep", withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/initial/deep/alpha_report.pdf", contents: Data())
        fm.createFile(atPath: root + "/initial/beta.txt", contents: Data())
        fm.createFile(atPath: root + "/initial/.git", contents: Data())   // excluded by default config
        // Explicit exclusions
        try? fm.createDirectory(atPath: root + "/skipme", withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/skipme/hidden_by_folder.txt", contents: Data())
        fm.createFile(atPath: root + "/initial/scratch.tmpx", contents: Data())
        // Downranking: an older normal file and a newer one inside a downranked folder
        try? fm.createDirectory(atPath: root + "/downranked", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: root + "/Thing.app/Contents", withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/Thing.app/Contents/inner_app_file", contents: Data())
        // A simulated cloud folder (crawled by CloudCrawler instead of fd)
        try? fm.createDirectory(atPath: root + "/cloudsim/Team Drive/sub", withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/cloudsim/Team Drive/cloud_doc.gdoc", contents: Data())
        fm.createFile(atPath: root + "/cloudsim/Team Drive/sub/cloud_sheet.xlsx", contents: Data())
        fm.createFile(atPath: root + "/cloudsim/Team Drive/.hidden_cloud", contents: Data())
        fm.createFile(atPath: root + "/cloudsim/Team Drive/junk.tmpx", contents: Data())   // excluded name
        fm.createFile(atPath: root + "/rankcheck_normal.txt", contents: Data())
        Thread.sleep(forTimeInterval: 1.1)
        fm.createFile(atPath: root + "/downranked/rankcheck_down.txt", contents: Data())

        // Copy Path quoting: every path must survive a round trip through the shell.
        let tricky = ["/Users/me/plain_file-1.txt", "/Users/me/My Drive/report (final).pdf",
                      "/Users/me/Bob's notes.md", "/tmp/a$HOME b", "/tmp/glob*?[x]", "/tmp/bang!", "/tmp/é ü",
                      "/tmp/semi;colon&amp", "/tmp/back\\slash", "/tmp/new\nline"]
        report(Actions.shellQuoted("/Users/me/plain_file-1.txt") == "/Users/me/plain_file-1.txt",
               "plain path copied without quotes")
        for t in tricky {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "printf %s " + Actions.shellQuoted(t)]
            let pipe = Pipe()
            p.standardOutput = pipe
            try? p.run()
            p.waitUntilExit()
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            report(out == t, "shell round trip: \(Actions.shellQuoted(t))")
        }

        // ⌘C copies the files themselves (as file URLs, with names as plain text), like Finder.
        let pb = NSPasteboard(name: NSPasteboard.Name("QuickFindSelfTest-\(getpid())"))
        Actions.copyFiles([SearchResult(path: "/tmp/one file.txt", isDir: false),
                           SearchResult(path: "/Applications/Safari.app", isDir: true)], to: pb)
        let urls = pb.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
        report(urls.map(\.path) == ["/tmp/one file.txt", "/Applications/Safari.app"], "⌘C puts file URLs on the pasteboard")
        report(pb.string(forType: .string) == "one file.txt\nSafari.app", "⌘C text representation is the file names")
        pb.releaseGlobally()

        // Never-download policy is active in this process.
        report(CloudCrawler.disableMaterialization() && CloudCrawler.materializationDisabled,
               "process refuses cloud materialization")

        // Daily schedule: next occurrence of HH:MM.
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let base = cal.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 2, minute: 30))!
        let n1 = RescanScheduler.nextDaily(after: base, time: "03:00", calendar: cal)
        let n2 = RescanScheduler.nextDaily(after: base, time: "01:15", calendar: cal)
        report(n1 == cal.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 3, minute: 0)), "daily 03:00 → later today")
        report(n2 == cal.date(from: DateComponents(year: 2026, month: 3, day: 11, hour: 1, minute: 15)), "daily 01:15 → tomorrow")
        report(RescanScheduler.nextDaily(after: base, time: "25:00", calendar: cal) == nil, "invalid time rejected")

        // Migration: old configs excluded cloud drives; they are indexed as cloud folders now.
        let legacy = #"{"excludedFolders": ["~/Library/Caches", "~/Library/CloudStorage", "~/Library/Mobile Documents"]}"#
        if let migrated = try? JSONDecoder().decode(Config.self, from: Data(legacy.utf8)) {
            report(migrated.excludedFolders == ["~/Library/Caches"] && migrated.cloudFolders == Config.defaultCloudFolders,
                   "migration moves cloud drives from excluded to cloud folders")
        } else { report(false, "migration decodes") }

        // Rescan interval units, and configs from before units existed.
        var iv = Config.defaults
        iv.cloudRescanEvery = 30; iv.cloudRescanUnit = "minutes"
        let m30 = iv.cloudRescanInterval
        iv.cloudRescanEvery = 2; iv.cloudRescanUnit = "days"
        let d2 = iv.cloudRescanInterval
        iv.cloudRescanEvery = 1; iv.cloudRescanUnit = "minutes"
        report(m30 == 1800 && d2 == 172_800 && iv.cloudRescanInterval == 300, "rescan interval units (5 min minimum)")
        if let old = try? JSONDecoder().decode(Config.self, from: Data(#"{"cloudRescanHours": 12}"#.utf8)) {
            report(old.cloudRescanEvery == 12 && old.cloudRescanUnit == "hours", "old hours-only setting migrates")
        } else { report(false, "old hours-only setting decodes") }

        var config = Config.load().0
        config.roots = [root]
        config.hideDownrankedWhenEmpty = false
        config.excludedFolders = [root + "/skipme"]
        config.excludedNames += ["*.tmpx"]
        // Replace the defaults (which downrank /private, where the scratch folder lives).
        config.downrankedFolders = [root + "/downranked"]
        config.downrankedNames = ["*.app/"]
        config.downrankInDateSizeSorts = true
        config.cloudFolders = [root + "/cloudsim"]
        config.cloudRescanMode = "manual"
        config.batteryUpdateSeconds = 10
        let store = IndexStore(config: config)
        store.start()
        waitUntil("initial crawl") { !store.status.indexing && store.status.count > 0 }
        expect("alpha report", contains: "alpha_report.pdf", store)
        expect("ext:txt", contains: "beta.txt", store)
        expect("initial/ deep", contains: "deep", store)
        expect(".git", lacks: ".git", store)
        expect("!alpha report", lacks: "alpha_report.pdf", store)
        // Path mode (⌘P): plain terms match the full path.
        report(search("initial deep", store).isEmpty, "'initial deep' (name mode) finds nothing")
        report(search("initial deep", store, matchPath: true).contains { $0.hasSuffix("/deep") },
               "path mode: 'initial deep' finds deep")
        expect("alpha !deep", contains: "alpha_report.pdf", store)
        report(!search("alpha !deep", store, matchPath: true).contains { $0.hasSuffix("/alpha_report.pdf") },
               "path mode: 'alpha !deep' excludes files inside deep/")
        expect("hidden_by_folder", lacks: "hidden_by_folder.txt", store)

        // Cloud folder: skipped by fd, crawled by CloudCrawler with the same rules.
        report(Indexer.fdArguments(config: config, root: root).contains("/cloudsim"), "fd is told to skip the cloud folder")
        expect("cloud_sheet", contains: "cloudsim/Team Drive/sub/cloud_sheet.xlsx", store)
        expect("cloud_doc", contains: "cloud_doc.gdoc", store)
        expect("hidden_cloud", contains: ".hidden_cloud", store)
        expect("junk", lacks: "junk.tmpx", store)
        let crawled = CloudCrawler.crawl(folders: [root + "/cloudsim"], excluder: ExcludeMatcher(config: config))
        report(crawled.entries == 5 && crawled.skippedDataless == 0,
               "cloud crawl finds 5 items (2 folders, 3 files), nothing skipped (got \(crawled.entries))")
        // A cloud-only rescan swaps in fresh results without a full rescan.
        try? fm.removeItem(atPath: root + "/cloudsim/Team Drive/cloud_doc.gdoc")
        fm.createFile(atPath: root + "/cloudsim/Team Drive/cloud_new.pages", contents: Data())
        var cloudDone: Bool?
        store.rescanCloud(deep: false, completion: { cloudDone = $0 })
        waitUntil("cloud rescan") { cloudDone != nil }
        report(cloudDone == true && !store.status.indexing, "cloud rescan finished without a full rescan")
        expect("cloud_new", contains: "cloud_new.pages", store)
        expect("cloud_doc", lacks: "cloud_doc.gdoc", store)
        report(store.status.cloudItems == 5 && store.status.lastCloudScan != nil, "cloud status updated")

        // "Also fetch folder listings" makes every rescan, including Rescan Now, a deep scan.
        var sawDeep: [Bool] = []
        let sched = RescanScheduler(run: { deep, _, done in sawDeep.append(deep); done(true) }, lastScan: { Date() })
        var deepCfg = config
        deepCfg.cloudDeepScan = true
        sched.configure(deepCfg)
        sched.runNow()
        deepCfg.cloudDeepScan = false
        sched.configure(deepCfg)
        sched.runNow()
        report(sawDeep == [true, false], "Rescan Now follows the deep-scan option (got \(sawDeep))")

        // Downranked folders don't apply inside cloud folders (option on), but do with it off.
        var dr = config
        dr.downrankedFolders = [root]
        let exempt = DownrankRules(config: dr)
        dr.cloudIgnoresDownrankedFolders = false
        let notExempt = DownrankRules(config: dr)
        let cloudFile = root + "/cloudsim/Team Drive/sub/cloud_sheet.xlsx"
        report(exempt.reason(for: cloudFile, isDir: false) == nil && exempt.reason(for: root + "/beta.txt", isDir: false) != nil,
               "cloud files exempt from downranked folders")
        report(notExempt.reason(for: cloudFile, isDir: false) != nil, "exemption off: cloud files downranked")
        expect("scratch", lacks: "scratch.tmpx", store)

        // Downranking: the newer file in a downranked folder is listed after the normal one…
        firstIs("rankcheck", sort: .modified(ascending: false), "rankcheck_normal.txt", store,
                "date sort lists downranked files after normal ones")
        let thing = results("Thing.app", store).first { $0.path.hasSuffix("/Thing.app") }
        report(thing?.downranked == false, "\"*.app/\" does not downrank the app bundle itself")
        let inner = results("inner_app_file", store).first
        report(inner?.downranked == true, "\"*.app/\" downranks what is inside the bundle")
        // …unless that option is off (pure date order), applied live without a rescan…
        var pure = config
        pure.downrankInDateSizeSorts = false
        store.updateSettings(pure)
        firstIs("rankcheck", sort: .modified(ascending: false), "rankcheck_down.txt", store,
                "with the option off, date sort is strictly by date")
        // …or the folder is no longer downranked (flags recomputed live).
        var noRule = config
        noRule.downrankedFolders = []
        store.updateSettings(noRule)
        firstIs("rankcheck", sort: .modified(ascending: false), "rankcheck_down.txt", store,
                "removing the downranked folder re-ranks without a rescan")
        report(results("rankcheck_down", store).first?.downranked == false, "flag cleared after rule removed")
        report(!store.status.indexing, "ranking changes did not trigger a rescan")
        store.updateSettings(config)

        // Fuzzy mode reads the cache file, which is saved right after the initial crawl.
        if config.resolvedFzf != nil {
            waitUntil("cache file") { IndexCache.isAvailable }
            spin(0.5)
            expect("alprep", contains: "alpha_report.pdf", store, fuzzy: true)
        }

        // Empty query lists recently modified files; editing a file moves it to the top.
        spin(1.1)
        let before = search("", store).first ?? ""
        report(!before.hasSuffix("/alpha_report.pdf"), "before edit, alpha_report.pdf is not the newest")
        try? Data("edited".utf8).write(to: URL(fileURLWithPath: root + "/initial/deep/alpha_report.pdf"))
        eventuallyFirst("", sort: .relevance, is: "alpha_report.pdf", store)
        // Size sort covers the whole match set.
        try? Data(count: 300_000).write(to: URL(fileURLWithPath: root + "/initial/big_blob.bin"))
        eventuallyFirst("", sort: .size(ascending: false), is: "big_blob.bin", store)

        // On battery in the background, changes are batched (10 s here)…
        store.setOnBattery(true)
        spin(0.3)
        report(store.currentLatency == 10, "background on battery: changes batched every 10 s (got \(store.currentLatency))")
        spin(1.2)
        fm.createFile(atPath: root + "/batched_change.txt", contents: Data())
        spin(2.0)
        expect("batched_change", lacks: "batched_change.txt", store)   // still held back by FSEvents
        // …but the moment the window is in use, held-back changes are delivered and latency drops.
        let tFocus = Date()
        store.setInteractive(true)
        eventually("batched_change", contains: "batched_change.txt", store)
        report(Date().timeIntervalSince(tFocus) < 1.0, String(format: "in use: held-back change visible in %.2fs", Date().timeIntervalSince(tFocus)))
        report(store.currentLatency == 0.2, "in use: changes picked up every 0.2 s, even on battery")
        fm.createFile(atPath: root + "/interactive_change.txt", contents: Data())
        let tLive = Date()
        eventually("interactive_change", contains: "interactive_change.txt", store)
        report(Date().timeIntervalSince(tLive) < 1.0, String(format: "in use: new change visible in %.2fs", Date().timeIntervalSince(tLive)))
        store.setInteractive(false)
        store.setOnBattery(false)
        spin(0.3)
        report(store.currentLatency == 1, "background on power: every 1 s")

        // Live: a new file inside an excluded folder stays out of the index.
        fm.createFile(atPath: root + "/skipme/live_excluded.txt", contents: Data())
        fm.createFile(atPath: root + "/live_marker_after_exclusion.txt", contents: Data())
        eventually("live_marker_after_exclusion", contains: "live_marker_after_exclusion.txt", store)
        expect("live_excluded", lacks: "live_excluded.txt", store)

        // Live create
        fm.createFile(atPath: root + "/gamma_live.md", contents: Data())
        eventually("gamma_live", contains: "gamma_live.md", store)

        // Folder moved in from outside the root, with contents
        let outside = root + "_outside"
        try? fm.removeItem(atPath: outside)
        try? fm.createDirectory(atPath: outside + "/sub", withIntermediateDirectories: true)
        fm.createFile(atPath: outside + "/sub/delta_inside.c", contents: Data())
        try? fm.moveItem(atPath: outside, toPath: root + "/moved_in")
        eventually("delta_inside", contains: "moved_in/sub/delta_inside.c", store)

        // Rename a folder: children follow
        try? fm.moveItem(atPath: root + "/initial", toPath: root + "/renamed")
        eventually("alpha_report", contains: "renamed/deep/alpha_report.pdf", store)
        eventually("alpha_report", lacks: "initial/deep/alpha_report.pdf", store)

        // Delete
        try? fm.removeItem(atPath: root + "/gamma_live.md")
        eventually("gamma_live", lacks: "gamma_live.md", store)
        try? fm.removeItem(atPath: root + "/moved_in")
        eventually("delta_inside", lacks: "delta_inside.c", store)


        // Newly created folder with files: contents arrive as their own events (no crawl).
        try? fm.createDirectory(atPath: root + "/fresh/inner", withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/fresh/inner/zeta_new.rs", contents: Data())
        eventually("zeta_new", contains: "fresh/inner/zeta_new.rs", store)

        // Changes made while the app is not running are replayed from FSEvents history on
        // the next launch, without a full re-crawl.
        store.flush()
        store.stop()
        spin(1.5)
        fm.createFile(atPath: root + "/epsilon_offline.txt", contents: Data())
        try? fm.removeItem(atPath: root + "/fresh/inner/zeta_new.rs")
        spin(1.5)
        let store2 = IndexStore(config: config)
        store2.start()
        spin(0.5)
        report(!store2.status.indexing, "relaunch does not trigger a full rescan")
        eventually("epsilon_offline", contains: "epsilon_offline.txt", store2)
        eventually("zeta_new", lacks: "zeta_new.rs", store2)
        expect("alpha report", contains: "renamed/deep/alpha_report.pdf", store2)

        store2.stop()

        // .gitignore: its rules are ignored by default (git-ignored files stay searchable) and
        // obeyed when respectGitignore is on. The .gitignore file itself is indexed either way.
        try? fm.createDirectory(atPath: root + "/repo/.git", withIntermediateDirectories: true)
        try? Data("secret.env\n".utf8).write(to: URL(fileURLWithPath: root + "/repo/.gitignore"))
        fm.createFile(atPath: root + "/repo/secret.env", contents: Data())
        for respect in [false, true] {
            var g = config
            g.respectGitignore = respect
            let s = IndexStore(config: g)
            s.start()
            waitUntil("gitignore crawl") { !s.status.indexing && s.status.count > 0 }
            spin(0.3)
            let label = respect ? "respectGitignore on" : "respectGitignore off"
            if respect {
                expect("secret.env", lacks: "secret.env", s)
            } else {
                eventually("secret.env", contains: "repo/secret.env", s)   // replayed from FSEvents history
            }
            eventually(".gitignore", contains: "repo/.gitignore", s)
            print("      (\(label))")
            s.stop()
        }

        try? fm.removeItem(atPath: root)
        print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }

    static func spin(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    static func waitUntil(_ what: String, timeout: Double = 30, _ cond: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !cond() && Date() < end { spin(0.05) }
        if !cond() { print("FAIL timeout waiting for \(what)"); failures += 1 }
    }

    static func search(_ q: String, _ store: IndexStore, fuzzy: Bool = false, matchPath: Bool = false,
                       sort: SortMode = .relevance) -> [String] {
        var out: [String]?
        store.search(q, fuzzy: fuzzy, matchPath: matchPath, sort: sort) { out = $0.results.map(\.path) }
        let end = Date().addingTimeInterval(10)
        while out == nil && Date() < end { spin(0.02) }
        return out ?? []
    }

    static func check(_ q: String, _ needle: String, _ want: Bool, _ store: IndexStore, fuzzy: Bool) -> Bool {
        search(q, store, fuzzy: fuzzy).contains { $0.hasSuffix("/" + needle) || $0.hasSuffix(needle) } == want
    }

    static func expect(_ q: String, contains needle: String, _ store: IndexStore, fuzzy: Bool = false) {
        report(check(q, needle, true, store, fuzzy: fuzzy), "\(fuzzy ? "fuzzy " : "")'\(q)' contains \(needle)")
    }

    static func expect(_ q: String, lacks needle: String, _ store: IndexStore) {
        report(check(q, needle, false, store, fuzzy: false), "'\(q)' lacks \(needle)")
    }

    static func eventually(_ q: String, contains needle: String, _ store: IndexStore) {
        let t0 = Date()
        var ok = false
        while !ok && Date().timeIntervalSince(t0) < 10 { ok = check(q, needle, true, store, fuzzy: false); if !ok { spin(0.1) } }
        report(ok, String(format: "live: '%@' contains %@ (%.1fs)", q, needle, Date().timeIntervalSince(t0)))
    }

    static func eventually(_ q: String, lacks needle: String, _ store: IndexStore) {
        let t0 = Date()
        var ok = false
        while !ok && Date().timeIntervalSince(t0) < 10 { ok = check(q, needle, false, store, fuzzy: false); if !ok { spin(0.1) } }
        report(ok, String(format: "live: '%@' lacks %@ (%.1fs)", q, needle, Date().timeIntervalSince(t0)))
    }

    static func eventuallyFirst(_ q: String, sort: SortMode, is name: String, _ store: IndexStore) {
        let t0 = Date()
        var ok = false
        while !ok && Date().timeIntervalSince(t0) < 10 {
            ok = search(q, store, sort: sort).first?.hasSuffix("/" + name) == true
            if !ok { spin(0.1) }
        }
        report(ok, String(format: "'%@' %@ → first is %@ (%.1fs)", q, "\(sort)", name, Date().timeIntervalSince(t0)))
    }

    static func results(_ q: String, _ store: IndexStore, sort: SortMode = .relevance) -> [SearchResult] {
        var out: [SearchResult]?
        store.search(q, fuzzy: false, sort: sort) { out = $0.results }
        let end = Date().addingTimeInterval(10)
        while out == nil && Date() < end { spin(0.02) }
        return out ?? []
    }

    static func firstIs(_ q: String, sort: SortMode, _ name: String, _ store: IndexStore, _ msg: String) {
        let t0 = Date()
        var ok = false
        while !ok && Date().timeIntervalSince(t0) < 5 {
            ok = results(q, store, sort: sort).first?.path.hasSuffix("/" + name) == true
            if !ok { spin(0.1) }
        }
        report(ok, msg)
    }

    static func report(_ ok: Bool, _ msg: String) {
        print("\(ok ? "PASS" : "FAIL")  \(msg)")
        if !ok { failures += 1 }
    }
}
