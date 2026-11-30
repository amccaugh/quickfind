import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var config = Config.defaults
    private var store: IndexStore!
    private var window: SearchWindowController!
    private var statusItem: NSStatusItem!
    private var hotKey: HotKey?
    private var hotkeyItem: NSMenuItem!
    private var prefs: PreferencesWindowController?
    private var scheduler: RescanScheduler!

    private var launchedAtLogin = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Never let this process trigger a cloud download (File Provider "dataless" items).
        if !CloudCrawler.disableMaterialization() { log.error("Could not disable cloud materialization") }
        // The launch Apple Event is only available this early.
        launchedAtLogin = LoginItem.launchedAsLoginItem()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMainMenu()
        let (cfg, err) = Config.load()
        config = cfg
        store = IndexStore(config: config)
        store.setOnBattery(PowerMonitor.shared.onBattery)
        window = SearchWindowController(store: store)
        buildStatusItem()
        registerHotKey()
        store.start()
        PowerMonitor.shared.observe { [weak self] onBattery in self?.store.setOnBattery(onBattery) }
        scheduler = RescanScheduler(run: { [weak self] deep, shouldStop, done in
            guard let store = self?.store else { done(true); return }
            store.rescanCloud(deep: deep, shouldStop: shouldStop) { finished in
                DispatchQueue.main.async { done(finished); self?.updatePrefsSchedule() }
            }
        }, lastScan: { [weak self] in self?.store.status.lastCloudScan })
        scheduler.configure(config)
        // Write back in the current format (migrates older config files).
        config.save()
        if let err { alert("Config error", err) }
        // Started by macOS at login: stay in the menu bar until the hotkey is pressed.
        if !launchedAtLogin && !CommandLine.arguments.contains("--background") { window.show() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        store.flush()
        store.stop()
    }

    /// Clicking the app in Finder/Dock while it's running brings the window up.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window.show()
        return false
    }

    // MARK: - Hotkey

    @discardableResult
    private func registerHotKey(alertOnFailure: Bool = true) -> Bool {
        hotKey = nil
        hotKey = HotKey(spec: config.hotkey) { [weak self] in self?.window.toggle() }
        let shown = HotKey.display(config.hotkey)
        hotkeyItem?.title = hotKey == nil ? "Hotkey \(shown) unavailable" : "Hotkey: \(shown)"
        let err = hotKey == nil ? "Could not register \(shown). It may be used by another app or the system." : nil
        prefs?.model.hotkeyError = err
        if let err, alertOnFailure {
            alert("Hotkey not registered", err + " Choose another in Preferences → General.")
        }
        return hotKey != nil
    }

    // MARK: - Menus

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "QuickFind")
            button.image?.isTemplate = true
        }
        let m = NSMenu()
        m.addItem(withTitle: "Show QuickFind", action: #selector(showWindow), keyEquivalent: "").target = self
        hotkeyItem = NSMenuItem(title: "Hotkey: \(config.hotkey)", action: nil, keyEquivalent: "")
        hotkeyItem.isEnabled = false
        m.addItem(hotkeyItem)
        m.addItem(.separator())
        m.addItem(withTitle: "Preferences…", action: #selector(showPreferences), keyEquivalent: ",").target = self
        m.addItem(withTitle: "Rescan Now", action: #selector(rescan), keyEquivalent: "").target = self
        m.addItem(withTitle: "Rescan Cloud Folders", action: #selector(rescanCloud), keyEquivalent: "").target = self
        m.addItem(withTitle: "Reload Settings File", action: #selector(reloadConfig), keyEquivalent: "").target = self
        m.addItem(.separator())
        m.addItem(withTitle: "Quit QuickFind", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = m
    }

    /// An accessory app still needs a main menu for ⌘X/⌘C/⌘V/⌘A/⌘Z in text fields.
    private func buildMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Preferences…", action: #selector(showPreferences), keyEquivalent: ",").target = self
        appMenu.addItem(withTitle: "Quit QuickFind", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    @objc private func showWindow() { window.show() }

    @objc private func rescan() { store.rescan() }

    @objc private func rescanCloud() { scheduler.runNow(deep: false) }

    private func updatePrefsSchedule() {
        prefs?.model.cloudNextRun = scheduler.nextRun
    }

    @objc private func showPreferences() {
        if prefs == nil {
            let model = PreferencesModel(config: config)
            model.onApply = { [weak self] c in self?.apply(c) }
            model.onRescanNow = { [weak self] in self?.store.rescan() }
            model.onRescanCloud = { [weak self] deep in self?.scheduler.runNow(deep: deep) }
            model.onHotkeyRecording = { [weak self] recording in
                // Don't let the current hotkey fire while the user records a new one.
                guard let self else { return }
                if recording { self.hotKey = nil } else { self.registerHotKey(alertOnFailure: false) }
            }
            prefs = PreferencesWindowController(model: model)
            bindPrefsToStore()
            updatePrefsSchedule()
        }
        prefs?.model.refreshLoginItem()
        prefs?.show()
    }

    private func bindPrefsToStore() {
        guard let model = prefs?.model, let store else { return }
        store.observeStatus { [weak model, weak store, weak self] st in
            guard let model, let store, store === self?.store else { return }
            model.status = st
        }
    }

    /// Applies new settings: saves them, re-registers the hotkey, and either rebuilds the
    /// index (indexing settings changed) or re-ranks live.
    private func apply(_ new: Config) {
        let old = config
        config = new
        config.save()
        if new.hotkey != old.hotkey { registerHotKey(alertOnFailure: false) }
        if new.indexFingerprint != old.indexFingerprint {
            log.notice("Indexing settings changed; rebuilding the index")
            store.flush()
            store.stop()
            store = IndexStore(config: config)
            store.setOnBattery(PowerMonitor.shared.onBattery)
            window.setStore(store)
            bindPrefsToStore()
            store.start()
        } else {
            store.updateSettings(config)
            if new.batteryUpdateSeconds != old.batteryUpdateSeconds { store.setOnBattery(PowerMonitor.shared.onBattery) }
            window.refreshNow()
        }
        let scheduleChanged = new.cloudFolders != old.cloudFolders || new.cloudRescanMode != old.cloudRescanMode
            || new.cloudRescanHours != old.cloudRescanHours || new.cloudRescanTime != old.cloudRescanTime
            || new.cloudRescanOnlyOnPower != old.cloudRescanOnlyOnPower || new.cloudDeepScan != old.cloudDeepScan
        if scheduleChanged { scheduler.configure(config); updatePrefsSchedule() }
    }

    /// Re-reads the settings file (for hand edits).
    @objc private func reloadConfig() {
        let (cfg, err) = Config.load()
        if let err { alert("Settings file error", err); return }
        prefs?.model.config = cfg
        apply(cfg)
    }

    private func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}

/// Launch at login as a standard macOS login item (System Settings → General → Login Items
/// → "Open at Login"), via SMAppService. Applies to the app bundle that is running now.
enum LoginItem {
    enum State { case enabled, disabled, requiresApproval }

    static var state: State {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        // .notFound is also what macOS reports before the first registration, so it is
        // treated as "off"; real problems surface as errors from register().
        default: return .disabled
        }
    }

    static var isEnabled: Bool {
        if case .enabled = state { return true }
        if case .requiresApproval = state { return true }
        return false
    }

    /// Returns an error message on failure.
    @discardableResult
    static func setEnabled(_ on: Bool) -> String? {
        do {
            if on {
                try SMAppService.mainApp.register()
                removeLegacyLaunchAgent()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    static func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }

    /// Earlier versions used ~/Library/LaunchAgents/com.local.quickfind.plist.
    private static func removeLegacyLaunchAgent() {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.local.quickfind.plist")
        try? FileManager.default.removeItem(at: url)
    }

    /// True if this process was started by macOS as a login item (checked at launch).
    static func launchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == AEEventID(kAEOpenApplication) else { return false }
        return event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
            == OSType(keyAELaunchedAsLogInItem)
    }
}
