import Foundation

/// Command-line benchmark / self-test, no GUI:
///   QuickFind --bench [--rebuild] query1 "query 2" ...
enum Bench {
    static func footprintMB() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? String(format: "%.0f MB", Double(info.phys_footprint) / 1e6) : "?"
    }

    static func run(_ args: [String]) -> Never {
        let (config, err) = Config.load()
        if let err { print(err) }
        var queries = args
        var rebuild = false
        if let i = queries.firstIndex(of: "--rebuild") { rebuild = true; queries.remove(at: i) }

        func ms(_ t0: DispatchTime) -> String {
            String(format: "%.1fms", Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6)
        }

        print("roots: \(config.expandedRoots)  fd: \(config.resolvedFd ?? "MISSING")  fzf: \(config.resolvedFzf ?? "MISSING")")
        var t0 = DispatchTime.now()
        var index: FileIndex? = rebuild ? nil : IndexCache.load(config: config)
        if let index {
            print("cache load: \(index.aliveCount) entries, \(index.dirs.count) folders in \(ms(t0)), memory \(footprintMB())")
        } else {
            t0 = DispatchTime.now()
            index = Indexer.buildIndex(config: config) { n in print("  indexing… \(n)") }
            guard let index else { print("indexing failed"); exit(1) }
            print("crawl: \(index.aliveCount) entries, \(index.dirs.count) folders in \(ms(t0)), memory \(footprintMB())")
            t0 = DispatchTime.now()
            IndexCache.save(index: index, fingerprint: config.indexFingerprint)
            print("cache save: \(ms(t0)), memory \(footprintMB())")
        }
        let idx = index!
        let mb = { (n: Int) in String(format: "%.1f", Double(n) / 1e6) }
        print("sizes MB: names \(mb(idx.names.count)) lower \(mb(idx.lowerNames.count)) dirPaths \(mb(idx.dirPaths.count)) "
              + "dirLower \(mb(idx.dirLower.count)) entries \(mb(idx.entries.count * MemoryLayout<Entry>.stride)) "
              + "dirs \(mb(idx.dirs.count * MemoryLayout<DirRec>.stride))")
        let fzf = FzfRunner()
        // Empty query: recently modified files, then the largest files.
        for (label, sort) in [("recent", SortMode.relevance), ("largest", SortMode.size(ascending: false))] {
            t0 = DispatchTime.now()
            let r = idx.search(ParsedQuery(""), sort: sort, options: SearchOptions(config: config),
                               limit: config.maxResults, isCancelled: { false })!
            print("\n=== (empty, \(label)): \(r.total) files in \(ms(t0))")
            for i in r.indices.prefix(5) {
                let date = Date(timeIntervalSince1970: TimeInterval(idx.mtimes[i]))
                print("   \(date)  \(idx.sizes[i] >> 10) KB  \(idx.path(of: i))")
            }
        }
        for q in queries {
            print("\n=== \(q)")
            for _ in 0..<2 {   // second run shows warm timing
                t0 = DispatchTime.now()
                let r = idx.search(ParsedQuery(q), limit: config.maxResults, isCancelled: { false })!
                print("substring: \(r.total) matches in \(ms(t0))")
            }
            let r = idx.search(ParsedQuery(q), limit: 5, isCancelled: { false })!
            for i in r.indices { print("   \(idx.path(of: i))") }
            for (label, opts) in [("newest first (your settings)", SearchOptions(config: config)),
                                  ("newest first (pure date order)", SearchOptions.plain)] {
                let rm = idx.search(ParsedQuery(q), sort: .modified(ascending: false), options: opts,
                                    limit: config.maxResults, isCancelled: { false })!
                print("\(label):")
                for i in rm.indices.prefix(5) { print("   \(idx.entries[i].downranked ? "↓" : " ") \(idx.path(of: i))") }
                if let needle = ProcessInfo.processInfo.environment["QF_FIND"],
                   let pos = rm.indices.firstIndex(where: { idx.path(of: $0).contains(needle) }) {
                    print("   → '\(needle)' is at position \(pos + 1)")
                }
            }
            if let fzfPath = config.resolvedFzf {
                t0 = DispatchTime.now()
                if let fr = fzf.run(query: q, fzfPath: fzfPath, input: IndexCache.pathsURL, limit: config.maxResults,
                                    isCancelled: { false }) {
                    print("fzf: \(fr.results.count)\(fr.truncated ? "+" : "") in \(ms(t0))")
                    for s in fr.results.prefix(5) { print("   \(s.path)") }
                }
            }
        }
        exit(0)
    }
}
