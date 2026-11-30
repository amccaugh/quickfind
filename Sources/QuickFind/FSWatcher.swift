import CoreServices
import Foundation

/// Watches the index roots with FSEvents and reports changed paths in batches.
final class FSWatcher {
    struct Change {
        let path: String
        let rescanSubtree: Bool   // FSEvents lost detail; the folder must be re-crawled
        let renamed: Bool         // moved/renamed: a folder may have arrived with contents
    }

    struct Batch {
        var changes: [Change]
        var lastEventId: FSEventStreamEventId
        var historyInvalid: Bool  // replay from a saved event ID is impossible: full rescan needed
    }

    private var stream: FSEventStreamRef?
    private let handler: (Batch) -> Void
    private let queue = DispatchQueue(label: "quickfind.fsevents")

    /// `since`: replay events after this ID (from a previous run), or nil for "from now".
    /// `exclusions`: up to 8 absolute folders whose events FSEvents should not deliver at all.
    /// `latency`: seconds FSEvents waits to batch changes (longer = fewer wakeups).
    init(roots: [String], since: FSEventStreamEventId?, exclusions: [String], latency: Double = 1.0,
         handler: @escaping (Batch) -> Void) {
        self.handler = handler
        guard !roots.isEmpty else { return }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
                           | kFSEventStreamCreateFlagWatchRoot)
        let callback: FSEventStreamCallback = { _, info, count, pathsPtr, flagsPtr, idsPtr in
            guard let info else { return }
            let watcher = Unmanaged<FSWatcher>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(pathsPtr, to: NSArray.self) as? [String] ?? []
            var batch = Batch(changes: [], lastEventId: 0, historyInvalid: false)
            batch.changes.reserveCapacity(count)
            for i in 0..<min(count, paths.count) {
                let f = Int(flagsPtr[i])
                batch.lastEventId = max(batch.lastEventId, idsPtr[i])
                if f & kFSEventStreamEventFlagHistoryDone != 0 { continue }
                if f & (kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged) != 0 {
                    batch.historyInvalid = true
                    continue
                }
                let rescan = f & (kFSEventStreamEventFlagMustScanSubDirs
                                  | kFSEventStreamEventFlagUserDropped
                                  | kFSEventStreamEventFlagKernelDropped) != 0
                var p = paths[i]
                while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
                batch.changes.append(Change(path: p, rescanSubtree: rescan,
                                            renamed: f & kFSEventStreamEventFlagItemRenamed != 0))
            }
            watcher.handler(batch)
        }
        let start = since ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
        stream = FSEventStreamCreate(kCFAllocatorDefault, callback, &ctx, roots as CFArray, start, latency, flags)
        if let stream {
            if !exclusions.isEmpty {
                FSEventStreamSetExclusionPaths(stream, Array(exclusions.prefix(8)) as CFArray)
            }
            FSEventStreamSetDispatchQueue(stream, queue)
            FSEventStreamStart(stream)
        }
    }

    static var currentEventId: FSEventStreamEventId { FSEventsGetCurrentEventId() }

    /// Delivers any changes FSEvents is still holding back (for its latency) right now.
    /// Returns after the handler has been called for them.
    func flush() {
        if let stream { FSEventStreamFlushSync(stream) }
    }

    func stop() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
    }

    deinit { stop() }
}
