import AppKit
import Quartz
import UniformTypeIdentifiers

final class SearchPanel: NSPanel {
    weak var controller: SearchWindowController?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if controller?.handleKeyEquivalent(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) { controller?.hide() }
}

/// Keeps keyboard flow natural when the table has focus: arrows navigate, Return opens,
/// Space previews, anything else goes back to the search field.
final class ResultsTableView: NSTableView {
    weak var controller: SearchWindowController?

    override func keyDown(with event: NSEvent) {
        switch Int(event.keyCode) {
        case 49: controller?.toggleQuickLook()                       // space
        case 36, 76: controller?.activateSelection(event.modifierFlags) // return / enter
        case 53: controller?.hide()                                   // esc
        case 123, 124, 125, 126, 115, 116, 119, 121: super.keyDown(with: event) // arrows, home/end, page
        default: controller?.forwardTyping(event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 && !selectedRowIndexes.contains(row) {
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        return row >= 0 ? controller?.contextMenu() : nil
    }
}

final class SearchWindowController: NSWindowController, NSWindowDelegate, NSSearchFieldDelegate,
    NSTableViewDataSource, NSTableViewDelegate, QLPreviewPanelDataSource, QLPreviewPanelDelegate {

    private var store: IndexStore
    private let searchField = NSSearchField()
    private let modeControl = NSSegmentedControl(labels: ["Substring", "Fuzzy (fzf)"], trackingMode: .selectOne,
                                                 target: nil, action: nil)
    private let pathButton = NSButton(title: "Path (⌘P)", target: nil, action: nil)
    private let table = ResultsTableView()
    private let statusLabel = NSTextField(labelWithString: "")
    private var results: [SearchResult] = []
    private var lastOutput: SearchOutput?
    private var storeStatus = IndexStore.Status()
    private var pendingSearch: DispatchWorkItem?
    private var quickLookActive = false
    private var flashMessage: String?
    private var refreshWork: DispatchWorkItem?
    private var resultsStale = false
    private var lastAppliedQuery: String?

    private var queryText: String { searchField.stringValue.trimmingCharacters(in: .whitespaces) }

    /// The sort applied inside the index (date and size cover the full match set).
    private var sortMode: SortMode {
        guard let sd = table.sortDescriptors.first else { return .relevance }
        switch sd.key {
        case "modified": return .modified(ascending: sd.ascending)
        case "size": return .size(ascending: sd.ascending)
        default: return .relevance
        }
    }

    private var fuzzy: Bool {
        get { UserDefaults.standard.bool(forKey: "fuzzyMode") }
        set { UserDefaults.standard.set(newValue, forKey: "fuzzyMode") }
    }

    /// ⌘P: match every term against the full path, not just the name.
    private var pathMode: Bool {
        get { UserDefaults.standard.bool(forKey: "pathMode") }
        set { UserDefaults.standard.set(newValue, forKey: "pathMode") }
    }

    private let iconCache = NSCache<NSString, NSImage>()
    private let sizeFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter(); f.countStyle = .file; return f
    }()
    private let dateFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .short; f.timeStyle = .short; return f
    }()

    init(store: IndexStore) {
        self.store = store
        let panel = SearchPanel(contentRect: NSRect(x: 0, y: 0, width: 900, height: 540),
                                styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                                backing: .buffered, defer: false)
        super.init(window: panel)
        panel.controller = self
        panel.delegate = self
        panel.title = "QuickFind"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .normal
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.minSize = NSSize(width: 500, height: 260)
        buildUI()
        panel.center()
        panel.setFrameAutosaveName("QuickFindWindow")
        setStore(store)
    }

    required init?(coder: NSCoder) { fatalError() }

    func setStore(_ s: IndexStore) {
        store = s
        storeStatus = s.status
        s.observeStatus { [weak self, weak s] st in
            guard let self, let s, s === self.store else { return }
            let indexChanged = st.revision != self.storeStatus.revision
            self.storeStatus = st
            self.updateStatusLabel()
            if indexChanged { self.scheduleRefresh() }
        }
        updateStatusLabel()
        runSearch()
    }

    /// Re-runs the current search now (e.g. after ranking settings changed).
    func refreshNow() {
        refreshWork?.cancel()
        refreshWork = nil
        runSearch()
    }

    /// Re-runs the current search after the index changes (e.g. a file was saved), at most
    /// about once a second, keeping the selection. Skipped for fuzzy queries (fzf is slow).
    /// Only while the window is focused: otherwise results are marked stale and refreshed when
    /// it is focused again, so an open window in the background costs no CPU.
    private func scheduleRefresh() {
        guard NSApp.isActive, window?.isKeyWindow == true else { resultsStale = true; return }
        guard refreshWork == nil else { return }
        if fuzzy && !queryText.isEmpty { return }
        let work = DispatchWorkItem { [weak self] in
            self?.refreshWork = nil
            self?.runSearch()
        }
        refreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    // MARK: - UI construction

    private func buildUI() {
        guard let panel = window else { return }
        let bg = NSVisualEffectView()
        bg.material = .menu
        bg.blendingMode = .behindWindow
        bg.state = .active
        panel.contentView = bg

        searchField.font = .systemFont(ofSize: 20)
        searchField.delegate = self
        searchField.focusRingType = .none
        searchField.sendsSearchStringImmediately = true
        (searchField.cell as? NSSearchFieldCell)?.cancelButtonCell = nil

        modeControl.selectedSegment = fuzzy ? 1 : 0
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.toolTip = "⌘F toggles between substring (Everything-style) and fuzzy (fzf) matching"
        modeControl.controlSize = .small

        pathButton.setButtonType(.pushOnPushOff)
        pathButton.bezelStyle = .rounded
        pathButton.controlSize = .small
        pathButton.target = self
        pathButton.action = #selector(pathButtonClicked)
        pathButton.toolTip = "⌘P toggles matching against the full path instead of just the file name"
        updatePathControls()

        let columns: [(String, String, CGFloat)] = [
            ("name", "Name", 300), ("folder", "Folder", 380), ("size", "Size", 80), ("modified", "Date Modified", 130),
        ]
        for (id, title, width) in columns {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            col.minWidth = 50
            col.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id != "modified" && id != "size")
            table.addTableColumn(col)
        }
        table.controller = self
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 22
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.backgroundColor = .clear
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        table.setDraggingSourceOperationMask([.copy, .link], forLocal: false)
        table.autosaveName = "QuickFindColumns"
        table.autosaveTableColumns = true
        // Default: newest first. "relevance" records an explicit ⌘0 so it survives relaunch.
        let key = UserDefaults.standard.string(forKey: "sortKey") ?? "modified"
        if key != "relevance" {
            let ascending = UserDefaults.standard.object(forKey: "sortAscending") as? Bool ?? false
            table.sortDescriptors = [NSSortDescriptor(key: key, ascending: ascending)]
        }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail

        let hint = NSTextField(labelWithString: "↩ open   ⌘↩ show in Finder   ⌥↩ Terminal   ⌘C copy   ⌥⌘C copy path   ⌘Y preview   ⌘F mode   ⌘P path")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        hint.alignment = .right
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for v in [searchField, pathButton, modeControl, scroll, statusLabel, hint] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            bg.addSubview(v)
        }
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: bg.topAnchor, constant: 30),
            searchField.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 14),
            searchField.trailingAnchor.constraint(equalTo: pathButton.leadingAnchor, constant: -10),
            pathButton.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            pathButton.trailingAnchor.constraint(equalTo: modeControl.leadingAnchor, constant: -6),
            searchField.heightAnchor.constraint(equalToConstant: 34),
            modeControl.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            modeControl.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: statusLabel.topAnchor, constant: -6),
            statusLabel.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 14),
            statusLabel.bottomAnchor.constraint(equalTo: bg.bottomAnchor, constant: -7),
            hint.leadingAnchor.constraint(greaterThanOrEqualTo: statusLabel.trailingAnchor, constant: 12),
            hint.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -14),
            hint.firstBaselineAnchor.constraint(equalTo: statusLabel.firstBaselineAnchor),
        ])
    }

    // MARK: - Show / hide

    /// The window stays open when another app is focused; the hotkey brings it to the
    /// front, or hides it if it is already the focused window.
    var isFrontmost: Bool { NSApp.isActive && window?.isVisible == true && window?.isKeyWindow == true }

    func toggle() { isFrontmost ? hide() : show() }

    func show() {
        guard let window else { return }
        NSApp.activate(ignoringOtherApps: true)
        let wasVisible = window.isVisible
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(searchField)
        searchField.currentEditor()?.selectAll(nil)
        if !wasVisible { runSearch() }   // results may be stale after being hidden
    }

    func hide() {
        if quickLookActive, QLPreviewPanel.sharedPreviewPanelExists() { QLPreviewPanel.shared().orderOut(nil) }
        window?.orderOut(nil)
        NSApp.hide(nil)  // hand focus back to the previous app
    }


    // MARK: - Searching

    func controlTextDidChange(_ obj: Notification) {
        pendingSearch?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.runSearch() }
        pendingSearch = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (fuzzy ? 0.12 : 0.03), execute: work)
    }

    /// In use: pick up file changes immediately (including ones held back while in the
    /// background) and refresh the results.
    func windowDidBecomeKey(_ notification: Notification) {
        store.setInteractive(true)
        resultsStale = false
        runSearch()
    }

    func windowDidResignKey(_ notification: Notification) {
        store.setInteractive(false)
    }

    private func runSearch() {
        resultsStale = false
        let text = queryText
        store.search(text, fuzzy: fuzzy, matchPath: pathMode, sort: sortMode) { [weak self] out in
            self?.apply(out, query: text)
        }
    }

    private func apply(_ out: SearchOutput, query: String) {
        // A refresh of the same query keeps the selection and scroll position.
        let isRefresh = query == lastAppliedQuery
        let previouslySelected = Set(selectedResults.map(\.path))
        let visibleTop = table.rows(in: table.visibleRect).location
        lastAppliedQuery = query
        lastOutput = out
        results = out.results
        if let sd = table.sortDescriptors.first, needsLocalSort(sd) { sortResults(sd) }
        table.reloadData()
        if !results.isEmpty {
            let keep = isRefresh ? IndexSet(results.indices.filter { previouslySelected.contains(results[$0].path) }) : []
            if !keep.isEmpty {
                table.selectRowIndexes(keep, byExtendingSelection: false)
                table.scrollRowToVisible(min(visibleTop, results.count - 1))
            } else {
                table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                table.scrollRowToVisible(0)
            }
        }
        updateStatusLabel()
        refreshQuickLook()
    }

    /// Name/folder sorts reorder the shown results; date/size are already sorted by the
    /// index, except for fuzzy results, which come back in fzf's order.
    private func needsLocalSort(_ sd: NSSortDescriptor) -> Bool {
        sd.key == "name" || sd.key == "folder" || (fuzzy && !queryText.isEmpty)
    }

    @objc private func modeChanged() {
        fuzzy = modeControl.selectedSegment == 1
        runSearch()
        updateStatusLabel()
    }

    func toggleMode() {
        modeControl.selectedSegment = fuzzy ? 0 : 1
        modeChanged()
    }

    @objc private func pathButtonClicked() {
        pathMode = pathButton.state == .on
        pathModeChanged()
    }

    func togglePathMode() {
        pathMode.toggle()
        pathModeChanged()
    }

    private func pathModeChanged() {
        updatePathControls()
        lastAppliedQuery = nil   // different matches: start at the top
        runSearch()
        updateStatusLabel()
    }

    /// The Path button is filled with the accent color while path mode is on.
    private func updatePathControls() {
        pathButton.state = pathMode ? .on : .off
        pathButton.bezelColor = pathMode ? .controlAccentColor : nil
        pathButton.contentTintColor = pathMode ? .white : nil
        searchField.placeholderString = pathMode
            ? "Search full paths…   (ext:pdf  file:  folder:  !exclude)"
            : "Search files…   (ext:pdf  file:  folder:  !exclude  path/part)"
    }

    private func updateStatusLabel() {
        var parts: [String] = []
        if let err = storeStatus.error {
            parts.append("⚠️ " + err)
        }
        if let flash = flashMessage {
            parts.append(flash)
        } else if queryText.isEmpty {
            var s: String
            switch sortMode {
            case .size(let asc): s = asc ? "Everything, smallest first" : "Everything, largest first"
            case .modified(true): s = "Everything, oldest first"
            default: s = "Recently modified"
            }
            let st = store.settings
            var hidden: [String] = []
            if st.hideDownrankedWhenEmpty { hidden.append("downranked items") }
            if st.hideFoldersWhenEmpty { hidden.append("folders") }
            if !hidden.isEmpty { s += " (hiding \(hidden.joined(separator: " and ")) — see Preferences → Ranking)" }
            parts.append(s)
        } else if let out = lastOutput {
            let n = NumberFormatter.localizedString(from: NSNumber(value: out.total), number: .decimal)
            var s = out.truncated ? (fuzzy ? "\(out.results.count)+ results" : "\(n) results (showing \(out.results.count))")
                                  : "\(n) results"
            s += String(format: " in %.0f ms", out.milliseconds)
            parts.append(s)
        }
        let count = NumberFormatter.localizedString(from: NSNumber(value: storeStatus.count), number: .decimal)
        parts.append("\(count) indexed")
        if storeStatus.indexing {
            let p = NumberFormatter.localizedString(from: NSNumber(value: storeStatus.progress), number: .decimal)
            parts.append("rescanning… \(p)")
        }
        parts.append((fuzzy ? "fuzzy" : "substring") + (pathMode ? ", full path" : ""))
        statusLabel.stringValue = parts.joined(separator: "  ·  ")
    }

    private func flash(_ msg: String) {
        flashMessage = msg
        updateStatusLabel()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.flashMessage = nil
            self?.updateStatusLabel()
        }
    }

    // MARK: - Keyboard

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.moveUp(_:)): moveSelection(-1)
        case #selector(NSResponder.moveDown(_:)): moveSelection(1)
        case #selector(NSResponder.scrollPageUp(_:)), #selector(NSResponder.pageUp(_:)): moveSelection(-15)
        case #selector(NSResponder.scrollPageDown(_:)), #selector(NSResponder.pageDown(_:)): moveSelection(15)
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)),
             #selector(NSResponder.insertLineBreak(_:)):
            activateSelection(NSApp.currentEvent?.modifierFlags ?? [])
        case #selector(NSResponder.cancelOperation(_:)): hide()
        default: return false
        }
        return true
    }

    /// Returns true if the shortcut was handled.
    func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch (mods, key) {
        // Same shortcuts as Finder: ⌘C copies the files, ⌥⌘C copies the path.
        case ([.command], "c"):
            // Copy selected text in the search field if there is any, otherwise the files.
            if let editor = window?.firstResponder as? NSTextView, editor.selectedRange().length > 0 { return false }
            copyFiles()
        case ([.command, .option], "c"): copyPaths(folders: false)
        case ([.command, .option, .shift], "c"): copyPaths(folders: true)
        case ([.command], "\r"): perform(Actions.reveal, hideAfter: false)
        case ([.option], "\r"): perform(Actions.openTerminal, hideAfter: false)
        case ([.command], "o"): perform(Actions.open, hideAfter: false)
        case ([.command], "r"): perform(Actions.reveal, hideAfter: false)
        case ([.command], "y"): toggleQuickLook()
        case ([.command], "f"): toggleMode()
        case ([.command], "p"): togglePathMode()
        case ([.command], "0"): clearSort()
        case ([.command], "w"): hide()
        case ([.command], "l"):
            window?.makeFirstResponder(searchField)
            searchField.currentEditor()?.selectAll(nil)
        default: return false
        }
        return true
    }

    private func moveSelection(_ delta: Int) {
        guard !results.isEmpty else { return }
        let cur = table.selectedRow
        let next = max(0, min(results.count - 1, (cur < 0 ? (delta > 0 ? -1 : results.count) : cur) + delta))
        table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        table.scrollRowToVisible(next)
    }

    func forwardTyping(_ event: NSEvent) {
        window?.makeFirstResponder(searchField)
        if let editor = searchField.currentEditor() {
            editor.selectedRange = NSRange(location: (searchField.stringValue as NSString).length, length: 0)
            editor.keyDown(with: event)
        }
    }

    // MARK: - Actions

    private var selectedResults: [SearchResult] {
        table.selectedRowIndexes.compactMap { $0 < results.count ? results[$0] : nil }
    }

    func activateSelection(_ flags: NSEvent.ModifierFlags) {
        if flags.contains(.command) { perform(Actions.reveal, hideAfter: false) }
        else if flags.contains(.option) { perform(Actions.openTerminal, hideAfter: false) }
        else { perform(Actions.open, hideAfter: false) }
    }

    private func perform(_ action: (SearchResult) -> Void, hideAfter: Bool) {
        let sel = selectedResults
        guard !sel.isEmpty else { return }
        if hideAfter { hide() }
        sel.prefix(20).forEach(action)
    }

    private func copyFiles() {
        let sel = selectedResults
        guard !sel.isEmpty else { return }
        Actions.copyFiles(sel)
        flash(sel.count == 1 ? "Copied “\(sel[0].name)”" : "Copied \(sel.count) items")
    }

    private func copyPaths(folders: Bool) {
        let sel = selectedResults
        guard !sel.isEmpty else { return }
        var paths = sel.map { folders ? $0.folder : $0.path }
        if folders { paths = paths.reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }
        Actions.copyPaths(paths)
        flash(paths.count == 1 ? "Copied \(folders ? "folder " : "")path" : "Copied \(paths.count) \(folders ? "folder " : "")paths")
    }

    @objc private func doubleClicked() {
        guard table.clickedRow >= 0 else { return }
        perform(Actions.open, hideAfter: false)
    }

    func contextMenu() -> NSMenu {
        let m = NSMenu()
        func item(_ title: String, _ sel: Selector, _ key: String = "", _ mods: NSEvent.ModifierFlags = []) {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = self
            m.addItem(i)
        }
        item("Open", #selector(menuOpen), "\r", [])
        item("Show in Finder", #selector(menuReveal), "\r", [.command])
        item("Open Terminal Here", #selector(menuTerminal), "\r", [.option])
        item("Quick Look", #selector(menuQuickLook), "y", [.command])
        m.addItem(.separator())
        item("Copy", #selector(menuCopyFiles), "c", [.command])
        item("Copy Path", #selector(menuCopyPath), "c", [.command, .option])
        item("Copy Folder Path", #selector(menuCopyFolder), "c", [.command, .option, .shift])
        item("Copy Name", #selector(menuCopyName))
        return m
    }

    @objc private func menuOpen() { perform(Actions.open, hideAfter: false) }
    @objc private func menuReveal() { perform(Actions.reveal, hideAfter: false) }
    @objc private func menuTerminal() { perform(Actions.openTerminal, hideAfter: false) }
    @objc private func menuQuickLook() { toggleQuickLook() }
    @objc private func menuCopyFiles() { copyFiles() }
    @objc private func menuCopyPath() { copyPaths(folders: false) }
    @objc private func menuCopyFolder() { copyPaths(folders: true) }
    @objc private func menuCopyName() {
        let sel = selectedResults
        guard !sel.isEmpty else { return }
        Actions.copy(sel.map(\.name).joined(separator: "\n"))
        flash("Copied name")
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let col = tableColumn, row < results.count else { return nil }
        let r = results[row]
        let id = col.identifier
        let cell = (tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView) ?? makeCell(id)
        switch id.rawValue {
        case "name":
            cell.textField?.stringValue = r.name
            cell.imageView?.image = icon(for: r)
            // Downranked items (Preferences → Ranking) are dimmed, with the reason in the tooltip.
            cell.textField?.textColor = r.downranked ? .tertiaryLabelColor : .labelColor
            cell.imageView?.alphaValue = r.downranked ? 0.5 : 1
            if r.downranked, let why = store.downrankReason(for: r.path, isDir: r.isDir) {
                cell.toolTip = "\(r.path)\n\nDownranked: \(why)\n(Preferences → Ranking)"
            } else {
                cell.toolTip = r.path
            }
        case "folder":
            cell.textField?.stringValue = r.folder
        case "size":
            cell.textField?.stringValue = r.size.map { sizeFormatter.string(fromByteCount: $0) } ?? ""
        case "modified":
            cell.textField?.stringValue = r.modified.map { dateFormatter.string(from: $0) } ?? ""
        default: break
        }
        return cell
    }

    private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let tf = NSTextField(labelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.lineBreakMode = id.rawValue == "folder" ? .byTruncatingMiddle : .byTruncatingTail
        tf.font = .systemFont(ofSize: 13)
        if id.rawValue == "size" { tf.alignment = .right }
        if id.rawValue != "name" { tf.textColor = .secondaryLabelColor }
        cell.addSubview(tf)
        cell.textField = tf
        if id.rawValue == "name" {
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(iv)
            cell.imageView = iv
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 16),
                iv.heightAnchor.constraint(equalToConstant: 16),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
            ])
        } else {
            tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4).isActive = true
        }
        NSLayoutConstraint.activate([
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    private func icon(for r: SearchResult) -> NSImage {
        let ext = (r.name as NSString).pathExtension.lowercased()
        // Bundles (apps etc.) have their own icons; plain folders and files share one per type.
        let key: String = (r.isDir && !ext.isEmpty) ? r.path : (r.isDir ? "/folder" : "." + ext)
        if let cached = iconCache.object(forKey: key as NSString) { return cached }
        let img: NSImage
        if r.isDir && !ext.isEmpty {
            img = NSWorkspace.shared.icon(forFile: r.path)
        } else if r.isDir {
            img = NSWorkspace.shared.icon(for: .folder)
        } else {
            img = NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        }
        img.size = NSSize(width: 16, height: 16)
        iconCache.setObject(img, forKey: key as NSString)
        return img
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        let sd = tableView.sortDescriptors.first
        UserDefaults.standard.set(sd?.key ?? "relevance", forKey: "sortKey")
        UserDefaults.standard.set(sd?.ascending ?? true, forKey: "sortAscending")
        if let sd, fuzzy && !queryText.isEmpty {
            // Don't re-run fzf just to reorder.
            let selected = Set(selectedResults.map(\.path))
            sortResults(sd)
            tableView.reloadData()
            tableView.selectRowIndexes(IndexSet(results.indices.filter { selected.contains(results[$0].path) }),
                                       byExtendingSelection: false)
        } else {
            lastAppliedQuery = nil   // new ordering: start at the top
            runSearch()
        }
        updateStatusLabel()
    }

    /// Back to relevance order (no column sort).
    func clearSort() {
        table.sortDescriptors = []
    }

    private func sortResults(_ sd: NSSortDescriptor) {
        let asc = sd.ascending
        func cmp<T: Comparable>(_ a: T, _ b: T) -> Bool { asc ? a < b : a > b }
        switch sd.key {
        case "name": results.sort { cmp($0.name.localizedStandardCompare($1.name).rawValue, 0) }
        case "folder": results.sort { cmp($0.folder.localizedStandardCompare($1.folder).rawValue, 0) }
        case "size": results.sort { cmp($0.size ?? -1, $1.size ?? -1) }
        case "modified": results.sort { cmp($0.modified ?? .distantPast, $1.modified ?? .distantPast) }
        default: break
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) { refreshQuickLook() }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        row < results.count ? results[row].url as NSURL : nil
    }

    // MARK: - Quick Look

    func toggleQuickLook() {
        if QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().orderOut(nil)
        } else if !selectedResults.isEmpty {
            quickLookActive = true
            QLPreviewPanel.shared().makeKeyAndOrderFront(nil)
        }
    }

    private func refreshQuickLook() {
        if QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().reloadData()
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        quickLookActive = true
        panel.dataSource = self
        panel.delegate = self
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
        quickLookActive = false
        if window?.isVisible == true { window?.makeKeyAndOrderFront(nil) }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { selectedResults.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        let sel = selectedResults
        return index < sel.count ? sel[index].url as NSURL : nil
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        switch Int(event.keyCode) {
        case 125, 126: table.keyDown(with: event); return true
        case 36, 76: panel.orderOut(nil); activateSelection(event.modifierFlags); return true
        default: return false
        }
    }
}
