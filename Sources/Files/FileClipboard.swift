import AppKit

/// ⌘C/⌘X/⌘V for files. File URLs go on the general pasteboard so copy and paste
/// work with Finder and other apps; the "cut" mark is ours and only stays valid
/// until something else writes to the pasteboard.
enum FileClipboard {
    private static var cutChangeCount: Int?
    private static var cutURLs: Set<URL> = []

    static func put(_ urls: [URL], cut: Bool) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
        cutChangeCount = cut ? pasteboard.changeCount : nil
        cutURLs = cut ? Set(urls.map(\.standardizedFileURL)) : []
    }

    static func contents() -> (urls: [URL], cut: Bool)? {
        let pasteboard = NSPasteboard.general
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                                options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return nil }
        return (urls, cutChangeCount == pasteboard.changeCount)
    }

    static func isCut(_ url: URL) -> Bool {
        cutChangeCount == NSPasteboard.general.changeCount && cutURLs.contains(url.standardizedFileURL)
    }

    static func clearCut() {
        cutChangeCount = nil
        cutURLs = []
    }
}
