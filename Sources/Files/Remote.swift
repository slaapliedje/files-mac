import AppKit
import CryptoKit

/// Where an SFTP lister points: `sftp://[user@]host[:port]/path`.
struct RemoteHost: Hashable {
    var user: String?
    var host: String
    var port: Int?

    /// "user@host", as ssh and scp take it.
    var destination: String { user.map { "\($0)@\(host)" } ?? host }
}

enum Remote {
    static func isRemote(_ url: URL) -> Bool { url.scheme == "sftp" }

    static func split(_ url: URL) -> (host: RemoteHost, path: String)? {
        guard isRemote(url), let host = url.host, !host.isEmpty else { return nil }
        let path = url.path
        return (RemoteHost(user: url.user, host: host, port: url.port), path.isEmpty ? "/" : path)
    }

    static func url(_ host: RemoteHost, _ path: String) -> URL {
        var components = URLComponents()
        components.scheme = "sftp"
        components.user = host.user
        components.host = host.host
        components.port = host.port
        components.path = path.isEmpty ? "/" : path
        return components.url!
    }

    /// Parses "sftp://…" or scp-style "[user@]host:[path]". The path may be
    /// empty, "~" or relative, all meaning the remote home.
    static func parse(_ text: String) -> (host: RemoteHost, path: String)? {
        if text.hasPrefix("sftp://") {
            guard let url = URL(string: text), let host = url.host, !host.isEmpty else { return nil }
            return (RemoteHost(user: url.user, host: host, port: url.port), url.path)
        }
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let destination = text[..<colon]
        guard !destination.isEmpty, !destination.contains("/"), !destination.hasPrefix("-"),
              !destination.contains(where: \.isWhitespace) else { return nil }
        let parts = destination.split(separator: "@", maxSplits: 1)
        let host = RemoteHost(user: parts.count == 2 ? String(parts[0]) : nil, host: String(parts.last!), port: nil)
        guard !host.host.isEmpty else { return nil }
        return (host, String(text[text.index(after: colon)...]))
    }

    /// How a location is shown and handed to shell commands: plain paths for
    /// local folders, "user@host:/path" (scp style) for remote ones.
    static func display(_ url: URL) -> String {
        guard let (host, path) = split(url) else { return url.path }
        if host.port != nil { return url.absoluteString }
        return "\(host.destination):\(path)"
    }

    /// Text that brings a lister back to `url`: a local path or an sftp:// URL.
    static func storable(_ url: URL) -> String {
        isRemote(url) ? url.absoluteString : url.path
    }

    // MARK: - Recent servers and ~/.ssh/config

    private static let recentsKey = "recentServers"

    static var recentServers: [String] { UserDefaults.standard.stringArray(forKey: recentsKey) ?? [] }

    static func remember(_ host: RemoteHost) {
        remember(host.port.map { "sftp://\(host.destination):\($0)" } ?? host.destination)
    }

    /// Anything the Connect dialog accepts, e.g. "smb://nas.local/photo".
    static func remember(_ entry: String) {
        let list = [entry] + recentServers.filter { $0 != entry }
        UserDefaults.standard.set(Array(list.prefix(12)), forKey: recentsKey)
    }

    /// Concrete `Host` names from ~/.ssh/config (patterns are skipped).
    static func configuredHosts() -> [String] {
        let file = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".ssh/config")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        var hosts: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
            guard words.first?.lowercased() == "host" else { continue }
            hosts += words.dropFirst().map(String.init).filter { !$0.contains(where: { "*?!".contains($0) }) }
        }
        return hosts
    }
}

/// Downloads remote files on demand so they can be opened, previewed,
/// dragged or handed to commands. Cleared at launch.
enum RemoteCache {
    static let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("org.mmga.Files/remote")

    private static let lock = NSLock()
    /// Where each cached file came from, and the server's date when fetched.
    nonisolated(unsafe) private static var origins: [String: (remote: URL, mtime: UInt32?)] = [:]

    static func clear() {
        try? FileManager.default.removeItem(at: root)
    }

    static func origin(of local: URL) -> (remote: URL, mtime: UInt32?)? {
        lock.withLock { origins[local.path] }
    }

    static func setOrigin(_ local: URL, remote: URL, mtime: UInt32?) {
        lock.withLock { origins[local.path] = (remote, mtime) }
    }

    private static func localURL(_ host: RemoteHost, _ path: String) -> URL {
        let key = "\(host.destination):\(host.port ?? 22)"
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent("\(host.host)-\(digest)").appendingPathComponent(path)
    }

    /// Local copies for remote URLs, in the same order. Local URLs pass through.
    /// A cached file is reused while the server's size and date still match.
    static func materialize(_ urls: [URL]) throws -> [URL] {
        try urls.map { url in
            guard let (host, path) = Remote.split(url) else { return url }
            let connection = try SFTPPool.shared.connection(for: host)
            let attributes = try connection.stat(path)
            let local = localURL(host, path)
            let fileManager = FileManager.default
            if !attributes.isDirectory,
               let values = try? local.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
               values.fileSize.map(UInt64.init) == attributes.size,
               values.contentModificationDate.map({ UInt32(clamping: Int($0.timeIntervalSince1970)) }) == attributes.mtime {
                return local
            }
            try? fileManager.removeItem(at: local)
            try fileManager.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
            if attributes.isDirectory {
                try connection.downloadTree(path, to: local)
            } else {
                try connection.download(path, to: local)
                setOrigin(local, remote: url, mtime: attributes.mtime)
            }
            return local
        }
    }
}

/// Real files for archive entries and remote files; anything else passes through.
enum VirtualFiles {
    static func isVirtual(_ url: URL) -> Bool {
        Remote.isRemote(url) || ArchiveSupport.split(url) != nil
    }

    static func materialize(_ urls: [URL]) throws -> [URL] {
        try ArchiveCache.materialize(RemoteCache.materialize(urls))
    }
}

/// Uploads cached copies of remote files when they're saved, so opening a
/// remote file in an editor (or F3 → $EDITOR) edits the file on the server.
final class RemoteEdits {
    static let shared = RemoteEdits()
    private var watched: [String: Date] = [:]
    private var timer: Timer?

    /// Starts watching the cached copies among `urls` (main thread).
    func watch(_ urls: [URL]) {
        for url in urls where RemoteCache.origin(of: url) != nil && watched[url.path] == nil {
            watched[url.path] = Self.modified(url)
        }
        guard timer == nil, !watched.isEmpty else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.tick() }
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
    }

    private func tick() {
        for (path, seen) in watched {
            let local = URL(fileURLWithPath: path)
            // Editors that save by replacing the file leave it briefly missing.
            guard FileManager.default.fileExists(atPath: path) else { continue }
            let now = Self.modified(local)
            guard now > seen, let origin = RemoteCache.origin(of: local) else { continue }
            watched[path] = now
            FileOperations.shared.enqueueUploadBack(local, to: origin.remote, expecting: origin.mtime)
        }
    }
}

/// When the app is started as ssh's SSH_ASKPASS helper, shows the question
/// in a dialog and prints the answer for ssh.
enum Askpass {
    static func runIfRequested() {
        let environment = ProcessInfo.processInfo.environment
        guard environment["MMGA_FILES_ASKPASS"] == "1", CommandLine.arguments.count > 1 else { return }
        let prompt = CommandLine.arguments.dropFirst().joined(separator: " ")
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.messageText = "SSH"
        alert.informativeText = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = environment["SSH_ASKPASS_PROMPT"]
        let lower = prompt.lowercased()
        if kind == "none" {
            alert.addButton(withTitle: "OK")
            alert.runModal()
            exit(0)
        }
        if kind == "confirm" || lower.contains("(yes/no") {
            let isHostKey = lower.contains("(yes/no")
            if isHostKey { alert.messageText = "Unknown or changed host key" }
            alert.addButton(withTitle: isHostKey ? "Connect" : "Allow")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { exit(1) }
            if isHostKey { print("yes") }
            exit(0)
        }
        let secret = ["password", "passphrase", "pin", "code", "token"].contains { lower.contains($0) }
        let field = secret ? NSSecureTextField() : NSTextField()
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { exit(1) }
        print(field.stringValue)
        exit(0)
    }
}
