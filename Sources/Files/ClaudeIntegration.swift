import AppKit
import Darwin
import UserNotifications

/// Claude Code support for the terminal pane:
/// - alerts (notification, Dock badge, bounce) when a tab needs you and you're
///   not looking at it;
/// - a socket that Claude Code hooks report to, for exact working/waiting/done
///   status. The hooks are installed only when you choose
///   Terminal > Install Claude Code Integration (they run this binary with
///   --claude-hook, which forwards the event and exits).
@MainActor
final class ClaudeIntegration: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ClaudeIntegration()

    private(set) var socketPath: String?
    nonisolated(unsafe) private var listener: Int32 = -1
    private var source: DispatchSourceRead?
    private var panes = NSHashTable<TerminalPane>.weakObjects()
    var authorized: Bool?   // nil: not asked yet

    /// The notification centre exists only for a bundled app (it raises an
    /// exception for a bare binary, such as a debug build).
    private let canNotify = Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil

    func start() {
        guard socketPath == nil else { return }
        if canNotify { UNUserNotificationCenter.current().delegate = self }
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("mmga-files-\(getpid()).sock")
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { close(fd); return }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
            buffer[path.utf8.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else { close(fd); return }
        chmod(path, 0o600)
        listener = fd
        socketPath = path
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .utility))
        let integration = self
        source.setEventHandler { integration.accept() }
        source.resume()
        self.source = source
    }

    func stop() {
        source?.cancel()
        if listener >= 0 { close(listener) }
        if let socketPath { unlink(socketPath) }
    }

    nonisolated private func accept() {
        let client = Darwin.accept(listener, nil, nil)
        guard client >= 0 else { return }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < 65536 {
            let n = read(client, &buffer, buffer.count)
            if n <= 0 { break }
            data.append(contentsOf: buffer[0..<n])
        }
        close(client)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let session = object["session"] as? String, let event = object["event"] as? String else { return }
        let message = object["message"] as? String ?? ""
        DispatchQueue.main.async {
            MainActor.assumeIsolated { ClaudeIntegration.shared.session(withID: session)?.hookEvent(event, message: message) }
        }
    }

    // MARK: - Panes and sessions

    func register(_ pane: TerminalPane) {
        start()
        panes.add(pane)
    }

    private func session(withID id: String) -> TerminalSession? {
        for pane in panes.allObjects { if let s = pane.sessions.first(where: { $0.id == id }) { return s } }
        return nil
    }

    /// Dock badge: how many tabs are waiting for you.
    func updateBadge() {
        let count = panes.allObjects.flatMap(\.sessions).filter { $0.unread }.count
        NSApp.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
    }

    // MARK: - Alerts

    func notify(title: String, body: String, session: TerminalSession) {
        updateBadge()
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        guard canNotify else { return }
        let center = UNUserNotificationCenter.current()
        let post = {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.userInfo = ["session": session.id]
            center.add(UNNotificationRequest(identifier: session.id, content: content, trigger: nil))
        }
        if authorized == true { post(); return }
        if authorized == false { return }
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            DispatchQueue.main.async {
                self.authorized = granted
                if granted { post() }
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    /// Clicking the notification brings up the tab that asked.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["session"] as? String
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
            NSApp.activate(ignoringOtherApps: true)
            if let id, let session = ClaudeIntegration.shared.session(withID: id), let pane = session.pane {
                pane.window?.makeKeyAndOrderFront(nil)
                (pane.window?.windowController as? MainWindowController)?.showTerminal(focus: false)
                pane.select(session)
            }
            }
            completionHandler()
        }
    }

    // MARK: - Hook helper (runs instead of the app)

    /// `Files --claude-hook`: Claude Code passes the hook's JSON on stdin. Forward
    /// it to the Files window it's running in (if any) and exit quietly; hooks
    /// must never print or fail, or Claude would see it.
    nonisolated static func runHookIfRequested() {
        guard CommandLine.arguments.contains("--claude-hook") else { return }
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["MMGA_FILES_SOCKET"], let session = environment["MMGA_FILES_SESSION"] else { exit(0) }
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let hook = (try? JSONSerialization.jsonObject(with: input) as? [String: Any]) ?? [:]
        let event = hook["hook_event_name"] as? String ?? ""
        var message = hook["message"] as? String ?? ""
        if message.isEmpty, event == "PermissionRequest", let tool = hook["tool_name"] as? String {
            message = "Allow \(tool)?"
        }
        let payload: [String: Any] = ["session": session, "event": event, "message": message]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { exit(0) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { exit(0) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { exit(0) }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
            buffer[path.utf8.count] = 0
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if connected == 0 { data.withUnsafeBytes { _ = write(fd, $0.baseAddress, data.count) } }
        close(fd)
        exit(0)
    }

    // MARK: - Installing the hooks (only when asked)

    static let hookEvents = ["UserPromptSubmit", "PreToolUse", "Notification", "Stop", "SessionEnd"]
    static var settingsURL: URL {
        if let path = ProcessInfo.processInfo.environment["MMGA_CLAUDE_SETTINGS"] { return URL(fileURLWithPath: path) }  // for testing
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/settings.json")
    }

    private static var hookCommand: String {
        shellQuote(Bundle.main.executablePath ?? "/Applications/Files.app/Contents/MacOS/Files") + " --claude-hook"
    }

    static var isInstalled: Bool {
        guard let data = try? Data(contentsOf: settingsURL), let text = String(data: data, encoding: .utf8) else { return false }
        return text.contains("--claude-hook")
    }

    /// Adds (or with `remove`, takes out) Files' hooks in ~/.claude/settings.json,
    /// keeping everything else and backing the file up first.
    static func setInstalled(_ install: Bool) throws -> URL? {
        let url = settingsURL
        var settings: [String: Any] = [:]
        var backup: URL?
        if let data = try? Data(contentsOf: url) {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw NSError(domain: "Files", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(url.path) isn't a JSON object."])
            }
            settings = object
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            backup = url.deletingLastPathComponent().appendingPathComponent("settings.json.files-backup-\(stamp)")
            try data.write(to: backup!)
        } else {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        for event in hookEvents {
            var groups = hooks[event] as? [[String: Any]] ?? []
            // Drop Files' own hooks, keeping everyone else's.
            groups = groups.compactMap { group in
                var group = group
                let entries = (group["hooks"] as? [[String: Any]] ?? []).filter {
                    !(($0["command"] as? String)?.contains("--claude-hook") ?? false)
                }
                if entries.isEmpty { return nil }
                group["hooks"] = entries
                return group
            }
            if install {
                var group: [String: Any] = ["hooks": [["type": "command", "command": hookCommand, "timeout": 5]]]
                if event == "PreToolUse" { group["matcher"] = "*" }
                groups.append(group)
            }
            hooks[event] = groups.isEmpty ? nil : groups
        }
        settings["hooks"] = hooks.isEmpty ? nil : hooks
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
        return backup
    }
}
