import AppKit
import SwiftUI

// MARK: - Model

/// Working copy of the settings shown in the Preferences window.
/// - Ranking and General changes are applied (and saved) right away.
/// - Indexing changes wait for "Apply & Rescan", because they rebuild the index.
final class PreferencesModel: ObservableObject {
    @Published var config: Config { didSet { scheduleLivePush() } }
    /// The settings currently in effect; indexing edits are compared against this.
    @Published private(set) var applied: Config
    @Published var status = IndexStore.Status()
    @Published var hotkeyError: String?
    @Published var launchAtLogin = LoginItem.isEnabled {
        didSet {
            guard launchAtLogin != LoginItem.isEnabled else { return }
            loginItemError = LoginItem.setEnabled(launchAtLogin)
            refreshLoginItem()
        }
    }
    @Published var loginItemError: String?
    @Published var loginItemNeedsApproval = false

    /// Re-reads the real state (the user can also change it in System Settings).
    func refreshLoginItem() {
        let enabled = LoginItem.isEnabled
        if launchAtLogin != enabled { launchAtLogin = enabled }
        if case .requiresApproval = LoginItem.state { loginItemNeedsApproval = true } else { loginItemNeedsApproval = false }
    }

    /// Applies (and saves) a full config; the app rebuilds the index if indexing settings changed.
    var onApply: ((Config) -> Void)?
    var onRescanNow: (() -> Void)?
    var onRescanCloud: (() -> Void)?
    @Published var cloudNextRun: Date?
    var onHotkeyRecording: ((Bool) -> Void)?

    private var pushWork: DispatchWorkItem?

    init(config: Config) {
        self.config = config
        self.applied = config
    }

    var indexingDirty: Bool { indexingDiffers(config, applied) }

    private func indexingDiffers(_ a: Config, _ b: Config) -> Bool {
        a.roots != b.roots || a.excludedFolders != b.excludedFolders || a.excludedNames != b.excludedNames
            || a.includeHidden != b.includeHidden || a.respectGitignore != b.respectGitignore
            || a.cloudFolders != b.cloudFolders
    }

    /// The current edits with the indexing settings left as they are in effect.
    private var liveConfig: Config {
        var c = config
        c.roots = applied.roots
        c.excludedFolders = applied.excludedFolders
        c.excludedNames = applied.excludedNames
        c.includeHidden = applied.includeHidden
        c.respectGitignore = applied.respectGitignore
        c.cloudFolders = applied.cloudFolders
        return c
    }

    private func scheduleLivePush() {
        pushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let live = self.liveConfig
            if live != self.applied {
                self.applied = live
                self.onApply?(live)
            }
        }
        pushWork = work
        // Short delay so typing in a list field doesn't re-rank on every keystroke.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func applyIndexing() {
        pushWork?.cancel()
        let c = config
        applied = c
        onApply?(c)
    }

    func revertIndexing() {
        var c = config
        c.roots = applied.roots
        c.excludedFolders = applied.excludedFolders
        c.excludedNames = applied.excludedNames
        c.includeHidden = applied.includeHidden
        c.respectGitignore = applied.respectGitignore
        c.cloudFolders = applied.cloudFolders
        config = c
    }

    func restoreDefaults(indexing: Bool) {
        let d = Config.defaults
        var c = config
        if indexing {
            c.roots = d.roots; c.excludedFolders = d.excludedFolders; c.excludedNames = d.excludedNames
            c.includeHidden = d.includeHidden; c.respectGitignore = d.respectGitignore
            c.cloudFolders = d.cloudFolders
        } else {
            c.downrankedFolders = d.downrankedFolders; c.downrankedNames = d.downrankedNames
            c.downrankInRelevance = d.downrankInRelevance; c.downrankInDateSizeSorts = d.downrankInDateSizeSorts
            c.hideDownrankedWhenEmpty = d.hideDownrankedWhenEmpty; c.hideFoldersWhenEmpty = d.hideFoldersWhenEmpty
            c.cloudIgnoresDownrankedFolders = d.cloudIgnoresDownrankedFolders
        }
        config = c
    }
}

// MARK: - Window

final class PreferencesWindowController: NSWindowController {
    let model: PreferencesModel

    init(model: PreferencesModel) {
        self.model = model
        let host = NSHostingController(rootView: PreferencesView(model: model))
        let window = NSWindow(contentViewController: host)
        window.title = "QuickFind Preferences"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 680, height: 640))
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("QuickFindPreferences")
        super.init(window: window)
    }

    required init?(coder: NSCoder) { fatalError() }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Views

struct PreferencesView: View {
    @ObservedObject var model: PreferencesModel

    var body: some View {
        TabView {
            IndexingTab(model: model).tabItem { Label("Indexing", systemImage: "folder") }
            RankingTab(model: model).tabItem { Label("Ranking", systemImage: "arrow.down.circle") }
            GeneralTab(model: model).tabItem { Label("General", systemImage: "gearshape") }
        }
        .padding(12)
        .frame(minWidth: 600, minHeight: 560)
    }
}

private struct IndexingTab: View {
    @ObservedObject var model: PreferencesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    StringListEditor(
                        title: "Folders to scan",
                        help: "Everything inside these folders is indexed, except what is excluded below.",
                        placeholder: "~/path/to/folder",
                        items: $model.config.roots, pickFolders: true)
                    CloudSection(model: model)
                    StringListEditor(
                        title: "Excluded folders",
                        help: "Never indexed and never searchable. Cloud-drive folders are excluded by default: "
                            + "scanning them makes macOS download folder listings and uses a lot of CPU.",
                        placeholder: "~/path/to/folder",
                        items: $model.config.excludedFolders, pickFolders: true)
                    StringListEditor(
                        title: "Excluded names",
                        help: "Any file or folder with a matching name, anywhere, is never indexed (with its contents). "
                            + "Wildcards allowed, case-insensitive: .git, node_modules, *.photoslibrary",
                        placeholder: "name or *.pattern",
                        items: $model.config.excludedNames, pickFolders: false)
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Include hidden files and folders (names starting with “.”)",
                               isOn: $model.config.includeHidden)
                        Toggle("Respect .gitignore rules", isOn: $model.config.respectGitignore)
                        Text("Off: files listed in .gitignore (build output, .env, data…) are still indexed. "
                             + "On: they are skipped during scans (files created while QuickFind is running are "
                             + "added until the next rescan). The .gitignore files themselves are indexed either way.")
                            .font(.caption).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 8)
                .padding(.trailing, 8)
            }
            Divider().padding(.vertical, 8)
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusLine).font(.caption)
                    if model.indexingDirty {
                        Text("Changes take effect after rescanning.").font(.caption).foregroundColor(.orange)
                    }
                }
                Spacer()
                Button("Restore Defaults") { model.restoreDefaults(indexing: true) }
                Button("Revert") { model.revertIndexing() }.disabled(!model.indexingDirty)
                if model.indexingDirty {
                    Button("Apply & Rescan") { model.applyIndexing() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Rescan Now") { model.onRescanNow?() }.disabled(model.status.indexing)
                }
            }
        }
    }

    private var statusLine: String {
        let s = model.status
        let n = NumberFormatter.localizedString(from: NSNumber(value: s.count), number: .decimal)
        var line = "\(n) items indexed"
        if s.indexing {
            let p = NumberFormatter.localizedString(from: NSNumber(value: s.progress), number: .decimal)
            line += " · scanning… \(p)"
        } else if let d = s.lastFullScan {
            let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short
            line += " · last full scan \(f.string(from: d))"
        }
        if let e = s.error { line += " · ⚠️ \(e)" }
        return line
    }
}

private struct RankingTab: View {
    @ObservedObject var model: PreferencesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Downranked items are still indexed and searchable, but are deliberately ranked lower. "
                         + "In results they are shown dimmed; hover over the name to see which rule applies.")
                        .fixedSize(horizontal: false, vertical: true)
                    StringListEditor(
                        title: "Downranked folders",
                        help: "These folders and everything inside them.",
                        placeholder: "~/path/to/folder",
                        items: $model.config.downrankedFolders, pickFolders: true)
                    StringListEditor(
                        title: "Downranked names",
                        help: "Matched against every part of the path, case-insensitive, wildcards allowed. "
                            + "“.*” covers hidden files and anything inside hidden folders. End a pattern with “/” "
                            + "to downrank only a folder’s contents: “*.app/” keeps apps themselves ranked normally.",
                        placeholder: "name, *.pattern or folder/",
                        items: $model.config.downrankedNames, pickFolders: false)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("What downranking does").font(.headline)
                        Toggle("Rank lower in relevance results (after other matches of the same quality)",
                               isOn: $model.config.downrankInRelevance)
                        Toggle("List after other files when sorting by Date Modified or Size",
                               isOn: $model.config.downrankInDateSizeSorts)
                        Text("Off: date and size sorts are strictly by date or size.")
                            .font(.caption).foregroundColor(.secondary)
                        Toggle("Downranked folders don’t apply inside cloud folders (e.g. ~/Library)",
                               isOn: $model.config.cloudIgnoresDownrankedFolders)
                        Text("Cloud drives live under ~/Library; without this, all cloud files would be dimmed.")
                            .font(.caption).foregroundColor(.secondary)
                        Text("Empty search (recent files list)").font(.headline).padding(.top, 8)
                        Toggle("Hide downranked items", isOn: $model.config.hideDownrankedWhenEmpty)
                        Toggle("Hide folders (folder dates change whenever anything inside changes)",
                               isOn: $model.config.hideFoldersWhenEmpty)
                    }
                }
                .padding(.vertical, 8)
                .padding(.trailing, 8)
            }
            Divider().padding(.vertical, 8)
            HStack {
                Text("Changes apply immediately; no rescan needed.").font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("Restore Defaults") { model.restoreDefaults(indexing: false) }
            }
        }
    }
}

private struct GeneralTab: View {
    @ObservedObject var model: PreferencesModel

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("Show/hide QuickFind:")
                    HotkeyRecorder(spec: $model.config.hotkey, onRecording: { model.onHotkeyRecording?($0) })
                        .frame(width: 180, height: 24)
                }
                Text("Click the button, then press a shortcut (Esc cancels). The hotkey brings the window "
                     + "to the front, or hides it if it is already focused.")
                    .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                if let err = model.hotkeyError {
                    Text("⚠️ " + err).font(.caption).foregroundColor(.red)
                }
            }
            Section {
                HStack {
                    Text("Pick up file changes every")
                    TextField("", value: $model.config.batteryUpdateSeconds, formatter: Self.intFormatter).frame(width: 44)
                    Stepper("", value: $model.config.batteryUpdateSeconds, in: 1...120).labelsHidden()
                    Text("seconds when on battery and QuickFind isn’t in use")
                }
                Text("QuickFind only reads your files; it never changes them. This sets how quickly it notices "
                     + "changes made by other apps. While the search window is in use, changes are picked up right away; "
                     + "on power, within a second.")
                    .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text("Maximum results shown:")
                    TextField("", value: $model.config.maxResults, formatter: Self.intFormatter)
                        .frame(width: 80)
                    Stepper("", value: $model.config.maxResults, in: 50...100_000, step: 250).labelsHidden()
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Toggle("Open QuickFind at login", isOn: $model.launchAtLogin)
                        Spacer()
                        Button("Login Items Settings…") { LoginItem.openSystemSettings() }
                    }
                    Text("Adds QuickFind to System Settings → General → Login Items. At login it starts in the "
                         + "menu bar without opening its window. Applies to this copy of the app: "
                         + (Bundle.main.bundlePath as NSString).abbreviatingWithTildeInPath)
                        .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    if model.loginItemNeedsApproval {
                        Text("⚠️ macOS needs your approval: turn QuickFind on in Login Items Settings.")
                            .font(.caption).foregroundColor(.orange)
                    }
                    if let err = model.loginItemError {
                        Text("⚠️ " + err).font(.caption).foregroundColor(.red)
                    }
                }
            }
            Section {
                ToolRow(name: "fd", path: model.config.resolvedFd, install: "brew install fd",
                        purpose: "scans folders (required)")
                ToolRow(name: "fzf", path: model.config.resolvedFzf, install: "brew install fzf",
                        purpose: "fuzzy mode (optional)")
            }
            Section {
                HStack {
                    Text("Settings file:")
                    Text((Config.fileURL.path as NSString).abbreviatingWithTildeInPath)
                        .foregroundColor(.secondary).textSelection(.enabled)
                    Spacer()
                    Button("Open") { NSWorkspace.shared.activateFileViewerSelecting([Config.fileURL]) }
                }
                HStack {
                    Text("Index cache:")
                    Text((IndexCache.directory.path as NSString).abbreviatingWithTildeInPath)
                        .foregroundColor(.secondary).textSelection(.enabled)
                    Spacer()
                    Button("Show") { NSWorkspace.shared.open(IndexCache.directory) }
                }
            }
        }
        .formStyle(.grouped)
    }

    static let intFormatter: NumberFormatter = {
        let f = NumberFormatter(); f.minimum = 1; f.maximum = 1_000_000; f.allowsFloats = false; return f
    }()
}

private struct ToolRow: View {
    let name: String
    let path: String?
    let install: String
    let purpose: String

    var body: some View {
        HStack {
            Text("\(name):").frame(width: 34, alignment: .leading)
            if let path {
                Text(path).foregroundColor(.secondary).textSelection(.enabled)
            } else {
                Text("not found — install with: \(install)").foregroundColor(.red).textSelection(.enabled)
            }
            Spacer()
            Text(purpose).font(.caption).foregroundColor(.secondary)
        }
    }
}

/// An editable list of strings with + / − buttons and an optional folder picker.
private struct StringListEditor: View {
    let title: String
    let help: String
    let placeholder: String
    @Binding var items: [String]
    let pickFolders: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(help).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                if items.isEmpty {
                    Text("None").foregroundColor(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                }
                ForEach(Array(items.indices), id: \.self) { i in
                    HStack(spacing: 6) {
                        TextField(placeholder, text: binding(i)).textFieldStyle(.plain)
                        Button { remove(i) } label: { Image(systemName: "minus.circle.fill") }
                            .buttonStyle(.borderless).foregroundColor(.secondary).help("Remove")
                    }
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(i % 2 == 0 ? Color.clear : Color.primary.opacity(0.04))
                }
            }
            .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.3)))
            HStack {
                if pickFolders {
                    Button("Add Folder…") { chooseFolders() }
                }
                Button { items.append("") } label: { Label(pickFolders ? "Type a Path" : "Add", systemImage: "plus") }
            }
            .controlSize(.small)
        }
    }

    private func binding(_ i: Int) -> Binding<String> {
        Binding(get: { i < items.count ? items[i] : "" },
                set: { if i < items.count { items[i] = $0 } })
    }

    private func remove(_ i: Int) {
        if i < items.count { items.remove(at: i) }
    }

    private func chooseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let p = (url.path as NSString).abbreviatingWithTildeInPath
            if !items.contains(p) { items.append(p) }
        }
    }
}

// MARK: - Hotkey recorder

struct HotkeyRecorder: NSViewRepresentable {
    @Binding var spec: String
    var onRecording: (Bool) -> Void

    func makeNSView(context: Context) -> HotkeyRecorderButton {
        let b = HotkeyRecorderButton()
        b.spec = spec
        b.onChange = { spec = $0 }
        b.onRecording = onRecording
        return b
    }

    func updateNSView(_ b: HotkeyRecorderButton, context: Context) {
        if !b.isRecording && b.spec != spec { b.spec = spec }
    }
}

final class HotkeyRecorderButton: NSButton {
    var spec = "" { didSet { updateTitle() } }
    var onChange: ((String) -> Void)?
    var onRecording: ((Bool) -> Void)?
    private(set) var isRecording = false {
        didSet { if oldValue != isRecording { updateTitle(); onRecording?(isRecording) } }
    }

    init() {
        super.init(frame: .zero)
        bezelStyle = .rounded
        target = self
        action = #selector(clicked)
        updateTitle()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    @objc private func clicked() {
        isRecording = true
        window?.makeFirstResponder(self)
    }

    override func resignFirstResponder() -> Bool {
        isRecording = false
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        if isRecording { capture(event) } else { super.keyDown(with: event) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isRecording && event.type == .keyDown { capture(event); return true }
        return super.performKeyEquivalent(with: event)
    }

    private func capture(_ event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 53 && mods.isEmpty { isRecording = false; return }   // Esc cancels
        guard let key = HotKey.name(forKeyCode: UInt32(event.keyCode)) else { NSSound.beep(); return }
        let isFunctionKey = key.count > 1 && key.hasPrefix("f") && Int(key.dropFirst()) != nil
        if mods.isEmpty && !isFunctionKey { NSSound.beep(); return }   // needs a modifier
        var parts: [String] = []
        if mods.contains(.control) { parts.append("ctrl") }
        if mods.contains(.option) { parts.append("alt") }
        if mods.contains(.shift) { parts.append("shift") }
        if mods.contains(.command) { parts.append("cmd") }
        parts.append(key)
        spec = parts.joined(separator: "+")
        isRecording = false
        onChange?(spec)
    }

    private func updateTitle() {
        title = isRecording ? "Press a shortcut…" : HotKey.display(spec)
    }
}

/// Cloud folders: list, schedule and status (Indexing tab).
private struct CloudSection: View {
    @ObservedObject var model: PreferencesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            StringListEditor(
                title: "Cloud folders",
                help: "Google Drive, Dropbox, OneDrive, iCloud Drive and similar. Scanned without downloading "
                    + "anything: folders whose contents aren’t on this Mac yet are listed but not looked inside. "
                    + "Changes are tracked live on a best-effort basis (QuickFind sees a change once the cloud app "
                    + "has synced it to this Mac); the rescans below catch anything that was missed.",
                placeholder: "~/Library/CloudStorage",
                items: $model.config.cloudFolders, pickFolders: true)
            HStack {
                Text("Rescan cloud folders:")
                Picker("", selection: $model.config.cloudRescanMode) {
                    Text("Every").tag("interval")
                    Text("Daily at").tag("daily")
                    Text("Only when I click Rescan").tag("manual")
                }
                .labelsHidden()
                .fixedSize()
                if model.config.cloudRescanMode == "interval" {
                    TextField("", value: $model.config.cloudRescanEvery, formatter: Self.everyFormatter)
                        .frame(width: 40)
                    Stepper("", value: $model.config.cloudRescanEvery, in: 1...999).labelsHidden()
                    Picker("", selection: $model.config.cloudRescanUnit) {
                        Text(model.config.cloudRescanEvery == 1 ? "minute" : "minutes").tag("minutes")
                        Text(model.config.cloudRescanEvery == 1 ? "hour" : "hours").tag("hours")
                        Text(model.config.cloudRescanEvery == 1 ? "day" : "days").tag("days")
                    }
                    .labelsHidden()
                    .fixedSize()
                } else if model.config.cloudRescanMode == "daily" {
                    DatePicker("", selection: timeBinding, displayedComponents: .hourAndMinute)
                        .labelsHidden()
                        .fixedSize()
                }
            }
            if model.config.cloudRescanMode == "interval" && model.config.cloudRescanUnit == "minutes"
                && model.config.cloudRescanEvery < 5 {
                Text("Rescans run at most every 5 minutes.").font(.caption).foregroundColor(.orange)
            }
            Toggle("Only rescan when connected to power", isOn: $model.config.cloudRescanOnlyOnPower)
            Toggle("Also fetch folder listings that aren’t on this Mac (never file contents)",
                   isOn: $model.config.cloudDeepScan)
            Text("Makes every cloud folder searchable. Each rescan may then briefly use the network and some CPU.")
                .font(.caption).foregroundColor(.secondary)
            Text(statusLine).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Rescan Cloud Folders Now") { model.onRescanCloud?() }
                .controlSize(.small)
            .disabled(model.status.cloudScanning || model.applied.cloudFolders.isEmpty)
        }
    }

    static let everyFormatter: NumberFormatter = {
        let f = NumberFormatter(); f.minimum = 1; f.maximum = 999; f.allowsFloats = false; return f
    }()

    private var timeBinding: Binding<Date> {
        Binding(get: {
            let parts = model.config.cloudRescanTime.split(separator: ":").compactMap { Int($0) }
            return Calendar.current.date(bySettingHour: parts.first ?? 3, minute: parts.count > 1 ? parts[1] : 0,
                                         second: 0, of: Date()) ?? Date()
        }, set: { d in
            let c = Calendar.current.dateComponents([.hour, .minute], from: d)
            model.config.cloudRescanTime = String(format: "%02d:%02d", c.hour ?? 3, c.minute ?? 0)
        })
    }

    private var statusLine: String {
        let s = model.status
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short
        if s.cloudScanning {
            let n = NumberFormatter.localizedString(from: NSNumber(value: s.cloudProgress), number: .decimal)
            return (s.cloudDeep ? "Deep scanning" : "Scanning") + " cloud folders… \(n) items"
        }
        var parts: [String] = []
        if s.cloudItems > 0 {
            parts.append(NumberFormatter.localizedString(from: NSNumber(value: s.cloudItems), number: .decimal) + " cloud items")
        }
        parts.append(s.lastCloudScan.map { "last scanned " + f.string(from: $0) } ?? "not scanned yet")
        if let next = model.cloudNextRun, model.config.cloudRescanMode != "manual" {
            parts.append("next ≈ " + f.string(from: next))
        }
        if s.cloudSkipped > 0 {
            parts.append(model.config.cloudDeepScan
                ? "\(s.cloudSkipped) folders not available offline (fetched at the next rescan)"
                : "\(s.cloudSkipped) folders not available offline (turn on “Also fetch folder listings” to include them)")
        }
        return parts.joined(separator: " · ")
    }
}
