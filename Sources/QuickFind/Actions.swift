import AppKit

/// Things you can do with a search result.
enum Actions {
    static func open(_ r: SearchResult) {
        NSWorkspace.shared.open(r.url)
    }

    static func reveal(_ r: SearchResult) {
        NSWorkspace.shared.activateFileViewerSelecting([r.url])
    }

    static func copyPath(_ r: SearchResult) {
        copy(r.path)
    }

    static func copyFolder(_ r: SearchResult) {
        copy(r.folder)
    }

    static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    /// Opens Terminal in the result's folder (or in the result itself if it is a folder).
    static func openTerminal(_ r: SearchResult) {
        let dir = URL(fileURLWithPath: r.isDir ? r.path : r.folder, isDirectory: true)
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
        NSWorkspace.shared.open([dir], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }
}
