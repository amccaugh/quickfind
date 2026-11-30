import Foundation
import IOKit.ps

/// Whether the Mac is running on battery, and notifications when that changes.
final class PowerMonitor {
    static let shared = PowerMonitor()
    private var source: CFRunLoopSource?
    private var handlers: [(Bool) -> Void] = []
    private(set) var onBattery = PowerMonitor.readOnBattery()

    static func readOnBattery() -> Bool {
        guard let type = IOPSGetProvidingPowerSourceType(nil)?.takeUnretainedValue() else { return false }
        return (type as String) == kIOPSBatteryPowerValue
    }

    /// Main thread only.
    func observe(_ handler: @escaping (Bool) -> Void) {
        handlers.append(handler)
        if source == nil {
            source = IOPSNotificationCreateRunLoopSource({ _ in
                DispatchQueue.main.async { PowerMonitor.shared.check() }
            }, nil)?.takeRetainedValue()
            if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode) }
        }
    }

    private func check() {
        let now = PowerMonitor.readOnBattery()
        guard now != onBattery else { return }
        onBattery = now
        handlers.forEach { $0(now) }
    }
}

/// Schedules cloud-folder rescans the battery-friendly way:
/// - "interval": NSBackgroundActivityScheduler, so macOS picks a moment when the Mac is idle
///   and not short on power (and can ask a running scan to stop);
/// - "daily": a wall-clock timer at HH:MM that also fires after wake if the Mac was asleep;
/// - "manual": nothing scheduled.
/// Weekly deep scans (fetching missing folder listings) always require power.
final class RescanScheduler {
    typealias Run = (_ deep: Bool, _ shouldStop: @escaping () -> Bool, _ done: @escaping (Bool) -> Void) -> Void

    private let run: Run
    private let lastScan: () -> Date?
    private var config = Config.defaults
    private var intervalActivity: NSBackgroundActivityScheduler?
    private var deepActivity: NSBackgroundActivityScheduler?
    private var catchUp: DispatchWorkItem?
    private var dailyTimer: DispatchSourceTimer?
    private var waitingForPower = false
    private(set) var nextRun: Date?

    static let deepInterval: TimeInterval = 7 * 24 * 3600
    private static let lastDeepKey = "lastDeepCloudScan"

    /// `run` performs a scan; `lastScan` returns when the cloud folders were last scanned.
    init(run: @escaping Run, lastScan: @escaping () -> Date?) {
        self.run = run
        self.lastScan = lastScan
        PowerMonitor.shared.observe { [weak self] onBattery in
            guard let self, !onBattery, self.waitingForPower else { return }
            self.waitingForPower = false
            log.notice("Power connected: running the postponed cloud scan")
            self.runNow(deep: false)
        }
    }

    /// (Re)applies the schedule from `config`. Main thread.
    func configure(_ config: Config) {
        self.config = config
        intervalActivity?.invalidate(); intervalActivity = nil
        deepActivity?.invalidate(); deepActivity = nil
        dailyTimer?.cancel(); dailyTimer = nil
        catchUp?.cancel(); catchUp = nil
        waitingForPower = false
        nextRun = nil
        guard !config.expandedCloudFolders.isEmpty else { return }

        switch config.cloudRescanMode {
        case "daily":
            scheduleDaily()
        case "manual":
            break
        default:
            let interval = TimeInterval(max(1, config.cloudRescanHours)) * 3600
            let a = NSBackgroundActivityScheduler(identifier: "com.local.quickfind.cloud-rescan")
            a.repeats = true
            a.interval = interval
            a.tolerance = interval / 4
            a.qualityOfService = .background
            a.schedule { [weak self, weak a] completion in
                guard let self, let a else { completion(.finished); return }
                DispatchQueue.main.async { self.activityFired(deep: false, activity: a, completion: completion) }
            }
            intervalActivity = a
            nextRun = (lastScan() ?? Date()).addingTimeInterval(interval)
            // NSBackgroundActivityScheduler waits a full interval after launch; catch up if overdue.
            scheduleCatchUp(ifOlderThan: interval)
        }

        if config.cloudDeepScan {
            let a = NSBackgroundActivityScheduler(identifier: "com.local.quickfind.cloud-deep-scan")
            a.repeats = true
            a.interval = RescanScheduler.deepInterval
            a.tolerance = 24 * 3600
            a.qualityOfService = .background
            a.schedule { [weak self, weak a] completion in
                guard let self, let a else { completion(.finished); return }
                DispatchQueue.main.async { self.activityFired(deep: true, activity: a, completion: completion) }
            }
            deepActivity = a
        }
    }

    /// Manual "Rescan Cloud Folders Now" (ignores the power rule: the user asked for it).
    func runNow(deep: Bool) {
        run(deep, { false }) { [weak self] finished in
            if finished && deep { UserDefaults.standard.set(Date(), forKey: RescanScheduler.lastDeepKey) }
            self?.refreshNextRun()
        }
    }

    // MARK: - Internals

    private func activityFired(deep: Bool, activity: NSBackgroundActivityScheduler,
                               completion: @escaping NSBackgroundActivityScheduler.CompletionHandler) {
        let needsPower = deep || config.cloudRescanOnlyOnPower
        if needsPower && PowerMonitor.shared.onBattery {
            log.notice("Cloud scan deferred: on battery")
            completion(.deferred)
            return
        }
        if deep, let last = UserDefaults.standard.object(forKey: RescanScheduler.lastDeepKey) as? Date,
           Date().timeIntervalSince(last) < RescanScheduler.deepInterval * 0.8 {
            completion(.finished)   // already done recently (e.g. manually)
            return
        }
        run(deep, { activity.shouldDefer }) { [weak self] finished in
            if finished && deep { UserDefaults.standard.set(Date(), forKey: RescanScheduler.lastDeepKey) }
            completion(finished ? .finished : .deferred)
            DispatchQueue.main.async { self?.refreshNextRun() }
        }
    }

    private func refreshNextRun() {
        switch config.cloudRescanMode {
        case "daily": break   // set when the timer is scheduled
        case "manual": nextRun = nil
        default: nextRun = (lastScan() ?? Date()).addingTimeInterval(TimeInterval(max(1, config.cloudRescanHours)) * 3600)
        }
    }

    /// Runs once, a couple of minutes after launch, if the last scan is older than `interval`.
    private func scheduleCatchUp(ifOlderThan interval: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let last = self.lastScan()
            if last == nil || Date().timeIntervalSince(last!) > interval {
                log.notice("Cloud scan overdue; running now")
                self.runIfPowered()
            }
        }
        catchUp = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: work)
    }

    private func runIfPowered() {
        if config.cloudRescanOnlyOnPower && PowerMonitor.shared.onBattery {
            waitingForPower = true
            log.notice("Cloud scan postponed until power is connected")
            return
        }
        runNow(deep: false)
    }

    private func scheduleDaily() {
        let now = Date()
        guard let next = RescanScheduler.nextDaily(after: now, time: config.cloudRescanTime) else { return }
        nextRun = next
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(wallDeadline: DispatchWallTime(timespec: timespec(tv_sec: Int(next.timeIntervalSince1970), tv_nsec: 0)),
                   leeway: .seconds(600))
        t.setEventHandler { [weak self] in
            self?.runIfPowered()
            self?.dailyTimer?.cancel()
            self?.scheduleDaily()
        }
        t.resume()
        dailyTimer = t
        // Missed today's slot (e.g. the Mac was off)? Catch up.
        if let previous = Calendar.current.date(byAdding: .day, value: -1, to: next) {
            let last = lastScan() ?? .distantPast
            if last < previous { scheduleCatchUp(ifOlderThan: now.timeIntervalSince(previous)) }
        }
    }

    /// Next occurrence of "HH:MM" strictly after `now`, in the current time zone.
    static func nextDaily(after now: Date, time: String, calendar: Calendar = .current) -> Date? {
        let parts = time.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else { return nil }
        return calendar.nextDate(after: now, matching: DateComponents(hour: parts[0], minute: parts[1]),
                                 matchingPolicy: .nextTime)
    }
}
