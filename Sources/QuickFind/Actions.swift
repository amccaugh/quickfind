import AppKit

/// Things you can do with a search result.
enum Actions {
    static func open(_ r: SearchResult) {
        NSWorkspace.shared.open(r.url)
    }

    static func reveal(_ r: SearchResult) {
        NSWorkspace.shared.activateFileViewerSelecting([r.url])
    }

    static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    /// Copies the files themselves, like ⌘C in Finder: paste into Finder to copy them,
    /// or into a text field to get their names.
    static func copyFiles(_ results: [SearchResult], to pasteboard: NSPasteboard = .general) {
        let items: [NSPasteboardItem] = results.map { r in
            let item = NSPasteboardItem()
            item.setString(r.url.absoluteString, forType: .fileURL)
            item.setString(r.name, forType: .string)
            return item
        }
        pasteboard.clearContents()
        pasteboard.writeObjects(items)
    }

    /// Copies paths ready to paste into a shell: paths with spaces or other special
    /// characters are wrapped in single quotes; several paths are separated by spaces.
    static func copyPaths(_ paths: [String]) {
        copy(paths.map(shellQuoted).joined(separator: " "))
    }

    /// Returns `path` unchanged if the shell needs no quoting, otherwise single-quoted
    /// (an embedded ' becomes '\'').
    static func shellQuoted(_ path: String) -> String {
        let safe = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-./+,:@%=^")
        if !path.isEmpty && path.unicodeScalars.allSatisfy({ safe.contains($0) }) { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Opens Terminal in the result's folder (or in the result itself if it is a folder).
    static func openTerminal(_ r: SearchResult) {
        let dir = URL(fileURLWithPath: r.isDir ? r.path : r.folder, isDirectory: true)
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
        NSWorkspace.shared.open([dir], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }
}
