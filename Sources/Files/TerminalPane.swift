import AppKit
import Darwin
import SwiftTerm

/// What Claude Code (or another agent) is doing in a tab.
enum AgentState: Equatable {
    case none            // no agent in the foreground
    case idle            // the agent is at its prompt
    case working
    case waiting(String) // needs you: a permission, a question
    case done
}

/// The embedded terminal: tabs of shells. While a shell sits at its prompt it
/// can follow the SOURCE lister (we type `cd` for it), and the lister follows
/// any `cd` typed in it. Each tab knows whether Claude Code is running in it
/// and what it's doing, and alerts you when it needs you.
final class TerminalPane: NSView {
    private(set) var sessions: [TerminalSession] = []
    private(set) var selected: TerminalSession?
    var onDirectoryChange: ((URL) -> Void)?
    var onExit: (() -> Void)?
    /// ⌘-click on a path in the output: (file, line).
    var onOpenPath: ((URL, Int?) -> Void)?

    private let tabBar = NSStackView()
    private let container = NSView()
    private var timer: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        tabBar.orientation = .horizontal
        tabBar.spacing = 2
        tabBar.edgeInsets = NSEdgeInsets(top: 2, left: 4, bottom: 2, right: 4)
        tabBar.translatesAutoresizingMaskIntoConstraints = false
        container.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tabBar)
        addSubview(container)
        NSLayoutConstraint.activate([
            tabBar.topAnchor.constraint(equalTo: topAnchor),
            tabBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            tabBar.heightAnchor.constraint(equalToConstant: 24),
            container.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: leadingAnchor),
            container.trailingAnchor.constraint(equalTo: trailingAnchor),
            container.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        ClaudeIntegration.shared.register(self)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The selected tab's terminal (what gets keyboard focus).
    var terminal: FilesTerminalView { (selected ?? sessions.first)?.view ?? placeholder }
    private lazy var placeholder = FilesTerminalView(frame: .zero)

    var isRunning: Bool { sessions.contains { $0.isRunning } }
    static func realPath(_ path: String) -> String { TerminalSession.realPath(path) }
    var isIdle: Bool { selected?.isIdle ?? false }

    // MARK: - Tabs

    func start(in directory: URL) {
        if sessions.isEmpty { newTab(in: directory) }
    }

    @discardableResult
    func newTab(in directory: URL, select: Bool = true) -> TerminalSession {
        let session = TerminalSession(pane: self)
        sessions.append(session)
        session.start(in: directory)
        if select { self.select(session) } else { rebuildTabs() }
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
        }
        return session
    }

    func select(_ session: TerminalSession) {
        selected?.view.removeFromSuperview()
        selected = session
        let view = session.view
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        session.seen()
        rebuildTabs()
        window?.makeFirstResponder(view)
    }

    func selectNext(_ delta: Int) {
        guard let selected, let index = sessions.firstIndex(where: { $0 === selected }), sessions.count > 1 else { return }
        select(sessions[(index + delta + sessions.count) % sessions.count])
    }

    func close(_ session: TerminalSession) {
        session.terminate()
        removeSession(session)
    }

    fileprivate func removeSession(_ session: TerminalSession) {
        guard let index = sessions.firstIndex(where: { $0 === session }) else { return }
        sessions.remove(at: index)
        session.view.removeFromSuperview()
        if selected === session {
            selected = nil
            if !sessions.isEmpty { select(sessions[min(index, sessions.count - 1)]) }
        }
        rebuildTabs()
        ClaudeIntegration.shared.updateBadge()
        if sessions.isEmpty {
            timer?.invalidate()
            timer = nil
            onExit?()
        }
    }

    func terminate() {
        timer?.invalidate()
        timer = nil
        sessions.forEach { $0.terminate() }
    }

    /// A tab with Claude Code in the foreground, preferring the selected one.
    var claudeSession: TerminalSession? {
        if let selected, selected.agentForeground { return selected }
        return sessions.first { $0.agentForeground }
    }

    // MARK: - Shell control (for the SOURCE lister and commands)

    /// cd the selected tab's shell to `directory` if it's idle and somewhere else.
    func follow(_ directory: URL) {
        guard Config.current.terminalFollows else { return }
        selected?.follow(directory)
    }

    /// Types a command into a shell, in `directory`: the selected tab if its shell
    /// is free, otherwise another free tab, otherwise a new one.
    func run(_ command: String, in directory: URL) -> Bool {
        if sessions.isEmpty { newTab(in: directory) }
        if let selected, selected.run(command, in: directory) { return true }
        if let free = sessions.first(where: { $0.isIdle }) {
            select(free)
            return free.run(command, in: directory)
        }
        let session = newTab(in: directory)
        return session.run(command, in: directory)
    }

    // MARK: - Status

    private func poll() {
        sessions.forEach { $0.poll() }
        rebuildTabs()
        if let selected, let directory = selected.directoryChanged(), Config.current.terminalFollows {
            onDirectoryChange?(URL(fileURLWithPath: directory))
        }
    }

    /// Whether `session` is on screen with keyboard focus (so alerts aren't needed).
    func isWatching(_ session: TerminalSession) -> Bool {
        guard NSApp.isActive, let window, window.isKeyWindow, !isHidden, selected === session else { return false }
        return true
    }

    func sessionChanged(_ session: TerminalSession) {
        rebuildTabs()
        ClaudeIntegration.shared.updateBadge()
    }

    private var lastTabTitles: [String] = []

    private func rebuildTabs() {
        let titles = sessions.map { ($0 === selected ? "1" : "0") + $0.tabTitle }
        guard titles != lastTabTitles || tabBar.arrangedSubviews.isEmpty else { return }
        lastTabTitles = titles
        tabBar.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for session in sessions {
            let button = TabButton(session: session, selected: session === selected, target: self, action: #selector(tabClicked(_:)))
            tabBar.addArrangedSubview(button)
        }
        let plus = NSButton(title: "+", target: self, action: #selector(plusClicked))
        plus.bezelStyle = .accessoryBarAction
        plus.controlSize = .small
        plus.toolTip = "New terminal tab (⌘T)"
        tabBar.addArrangedSubview(plus)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        tabBar.addArrangedSubview(spacer)
    }

    @objc private func tabClicked(_ sender: TabButton) {
        guard let session = sender.session else { return }
        select(session)
    }

    @objc private func plusClicked() {
        let directory = selected?.currentDirectory.map { URL(fileURLWithPath: $0) } ?? URL(fileURLWithPath: NSHomeDirectory())
        newTab(in: directory)
    }

    func showContextMenu(for session: TerminalSession, at event: NSEvent, in view: NSView) {
        let menu = NSMenu()
        let close = menu.addItem(withTitle: "Close Tab", action: #selector(closeFromMenu(_:)), keyEquivalent: "")
        close.target = self
        close.representedObject = session
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    @objc private func closeFromMenu(_ sender: NSMenuItem) {
        guard let session = sender.representedObject as? TerminalSession else { return }
        if session.isIdle || !session.isRunning || confirmClose(session) { close(session) }
    }

    func confirmClose(_ session: TerminalSession) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Close this tab?"
        alert.informativeText = "\(session.foregroundName ?? "A program") is still running in it."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// A tab in the pane's tab bar: the program or folder, and Claude's state.
final class TabButton: NSButton {
    weak var session: TerminalSession?

    init(session: TerminalSession, selected: Bool, target: AnyObject, action: Selector) {
        self.session = session
        super.init(frame: .zero)
        self.target = target
        self.action = action
        bezelStyle = .accessoryBarAction
        controlSize = .small
        setButtonType(.pushOnPushOff)
        state = selected ? .on : .off
        let title = NSMutableAttributedString()
        if let (glyph, color) = session.statusGlyph {
            title.append(NSAttributedString(string: glyph + " ", attributes: [.foregroundColor: color,
                                                                          .font: NSFont.systemFont(ofSize: 11, weight: .bold)]))
        }
        title.append(NSAttributedString(string: session.tabTitle, attributes: [.font: NSFont.systemFont(ofSize: 11)]))
        attributedTitle = title
        toolTip = session.tabToolTip
        lineBreakMode = .byTruncatingMiddle
        widthAnchor.constraint(lessThanOrEqualToConstant: 260).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func rightMouseDown(with event: NSEvent) {
        guard let session, let pane = target as? TerminalPane else { return }
        pane.showContextMenu(for: session, at: event, in: self)
    }

    override func otherMouseDown(with event: NSEvent) {   // middle-click closes, as in browsers
        guard let session, let pane = target as? TerminalPane else { return }
        if session.isIdle || !session.isRunning || pane.confirmClose(session) { pane.close(session) }
    }
}

/// One tab: a shell, the program in its foreground and that program's state.
final class TerminalSession: NSObject, LocalProcessTerminalViewDelegate {
    let id = UUID().uuidString
    let view = FilesTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 220))
    weak var pane: TerminalPane?

    private(set) var title = ""
    private(set) var foregroundName: String?
    private(set) var agentForeground = false
    private(set) var progress: Int?
    private(set) var unread = false
    /// Set once a Claude Code hook reports for this tab: its state is then exact.
    private(set) var hooksReporting = false
    var agent: AgentState = .none {
        didSet { if agent != oldValue { stateChanged(from: oldValue) } }
    }

    private var startedAt = Date.distantPast
    private var lastDirectory: String?
    private var reportedDirectory: String?
    private var lastOutputAt = Date.distantPast
    private var lastInputAt = Date.distantPast

    init(pane: TerminalPane) {
        self.pane = pane
        super.init()
        view.processDelegate = self
        view.session = self
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.optionAsMetaKey = Config.current.optionAsMeta
    }

    var isRunning: Bool { view.process?.running ?? false }

    func start(in directory: URL) {
        guard !isRunning else { return }
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["TERM_PROGRAM"] = "MMGA-Files"
        environment["LANG"] = environment["LANG"] ?? "en_US.UTF-8"
        environment["MMGA_FILES_SESSION"] = id
        if let socket = ClaudeIntegration.shared.socketPath { environment["MMGA_FILES_SOCKET"] = socket }
        let shell = environment["SHELL"] ?? "/bin/zsh"
        var args = ["-l"]
        if Config.current.shellIntegration { ShellIntegration.prepare(shell: shell, environment: &environment, args: &args) }
        view.startProcess(executable: shell, args: args,
                          environment: environment.map { "\($0.key)=\($0.value)" },
                          currentDirectory: directory.path)
        startedAt = Date()
        lastDirectory = Self.realPath(directory.path)
        reportedDirectory = lastDirectory
    }

    func terminate() {
        guard isRunning else { return }
        kill(view.process.shellPid, SIGHUP)
    }

    /// True when the shell itself, not a program it launched, owns the terminal.
    var isIdle: Bool {
        guard isRunning else { return false }
        let fd = view.process.childfd
        return fd >= 0 && tcgetpgrp(fd) == view.process.shellPid
    }

    private var foregroundPid: pid_t? {
        guard isRunning else { return nil }
        let fd = view.process.childfd
        guard fd >= 0 else { return nil }
        let group = tcgetpgrp(fd)
        return group > 0 ? group : nil
    }

    var currentDirectory: String? {
        guard isRunning else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(view.process.shellPid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: info.pvi_cdir.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func type(_ line: String) {
        // ⌃E ⌃U clears whatever is on the prompt line first.
        view.send(txt: "\u{05}\u{15}" + line + "\r")
    }

    func follow(_ directory: URL) {
        guard isIdle else { return }
        let target = Self.realPath(directory.path)
        guard currentDirectory != target else { return }
        lastDirectory = target
        reportedDirectory = target
        // The leading space keeps it out of history with HIST_IGNORE_SPACE/ignorespace.
        type(" cd -- \(shellQuote(directory.path))")
    }

    func run(_ command: String, in directory: URL) -> Bool {
        if !isRunning { start(in: directory) }
        let justStarted = Date().timeIntervalSince(startedAt) < 2
        guard justStarted || isIdle else { return false }
        var line = command
        if !justStarted, currentDirectory != Self.realPath(directory.path) {
            line = "cd -- \(shellQuote(directory.path)) && \(command)"
        }
        type(line)
        return true
    }

    /// The shell's new directory, once, after a `cd` typed by the user.
    func directoryChanged() -> String? {
        guard isIdle, let directory = currentDirectory, directory != reportedDirectory else { return nil }
        reportedDirectory = directory
        lastDirectory = directory
        return directory
    }

    /// Inserts text at the prompt without pressing Return.
    func insert(_ text: String) {
        view.send(txt: text)
    }

    // MARK: - Foreground program and agent state

    func poll() {
        if let pid = foregroundPid, pid != view.process.shellPid {
            foregroundName = ProcessInfo2.name(pid)
            agentForeground = ProcessInfo2.isClaude(pid)
        } else {
            foregroundName = nil
            agentForeground = false
            progress = nil              // back at the prompt: whatever reported progress is gone
        }
        if !agentForeground {
            if agent != .none { agent = .none }
            hooksReporting = false
            return
        }
        if hooksReporting { if agent == .none { agent = .idle }; return }
        // Without hooks: busy output that isn't the echo of your typing means it's working.
        let now = Date()
        let recentOutput = now.timeIntervalSince(lastOutputAt) < 1.2
        let typing = now.timeIntervalSince(lastInputAt) < 1.2
        switch agent {
        case .waiting: break                          // until you answer
        case .working: if !recentOutput { agent = .idle }
        default: if recentOutput && !typing { agent = .working } else if agent == .none { agent = .idle }
        }
    }

    private func stateChanged(from old: AgentState) {
        switch agent {
        case .waiting(let message):
            alert(title: "Claude needs you", body: message.isEmpty ? "Waiting for your answer" : message)
        case .done:
            if old == .working { alert(title: "Claude finished", body: "Ready for your next prompt") }
        case .idle:
            // Without hooks, working -> idle is the end of a turn.
            if old == .working, !hooksReporting { alert(title: "Claude finished", body: "Ready for your next prompt") }
        default: break
        }
        pane?.sessionChanged(self)
    }

    private func alert(title: String, body: String) {
        guard let pane, !pane.isWatching(self) else { return }
        unread = true
        let folder = currentDirectory.map { ($0 as NSString).lastPathComponent } ?? ""
        ClaudeIntegration.shared.notify(title: title, body: folder.isEmpty ? body : "\(folder): \(body)", session: self)
        pane.sessionChanged(self)
    }

    /// You're looking at this tab: it no longer needs attention.
    func seen() {
        guard unread else { return }
        unread = false
        pane?.sessionChanged(self)
    }

    /// A Claude Code hook event (from the integration, if installed).
    func hookEvent(_ event: String, message: String) {
        hooksReporting = true
        switch event {
        case "UserPromptSubmit", "PreToolUse", "PostToolUse", "SubagentStart": agent = .working
        case "Notification", "PermissionRequest": agent = .waiting(message)
        case "Stop": agent = .done
        case "SessionEnd": agent = .none; hooksReporting = false
        default: break
        }
    }

    // MARK: - From the terminal view

    func outputArrived() { lastOutputAt = Date() }

    func userTyped() {
        lastInputAt = Date()
        if case .waiting = agent { agent = agentForeground ? .working : .none }
        if agent == .done { agent = .idle }
        seen()
    }

    /// BEL, OSC 9, OSC 777 or a kitty notification.
    func attentionRequested(_ message: String) {
        if agentForeground, !hooksReporting { agent = .waiting(message) }
        else if !agentForeground, let pane, !pane.isWatching(self) {
            unread = true
            ClaudeIntegration.shared.notify(title: foregroundName ?? "Terminal",
                                            body: message.isEmpty ? "Needs attention" : message, session: self)
            pane.sessionChanged(self)
        }
    }

    func progressChanged(_ value: Int?) {
        progress = value
        pane?.sessionChanged(self)
    }

    // MARK: - Tab presentation

    var tabTitle: String {
        var name: String
        if agentForeground { name = "Claude" }
        else if let foregroundName { name = foregroundName }
        else { name = currentDirectory.map { $0 == NSHomeDirectory() ? "~" : ($0 as NSString).lastPathComponent } ?? "shell" }
        switch agent {
        case .working: name += progress.map { " \($0)%" } ?? " · working"
        case .waiting: name += " · needs you"
        case .done: name += " · done"
        default: break
        }
        return name
    }

    var tabToolTip: String {
        var lines = [currentDirectory ?? ""]
        if case .waiting(let message) = agent, !message.isEmpty { lines.append(message) }
        if agentForeground && !hooksReporting {
            lines.append("Install the Claude Code integration (Terminal menu) for exact status.")
        }
        return lines.joined(separator: "\n")
    }

    var statusGlyph: (String, NSColor)? {
        switch agent {
        case .working: return ("◐", .systemOrange)
        case .waiting: return ("●", .systemRed)
        case .done: return ("✓", .systemGreen)
        default: return unread ? ("●", .systemBlue) : nil
        }
    }

    // MARK: - LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) { self.title = title }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pane?.removeSession(self)
        }
    }
}

/// Names and arguments of other processes (for spotting Claude Code).
enum ProcessInfo2 {
    static func name(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    static func arguments(_ pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })
        var index = 4
        while index < size && buffer[index] != 0 { index += 1 }       // executable path
        while index < size && buffer[index] == 0 { index += 1 }
        var args: [String] = []
        while args.count < argc && index < size {
            let start = index
            while index < size && buffer[index] != 0 { index += 1 }
            args.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return args
    }

    /// Claude Code runs as `claude` (native build) or as node/bun running its script.
    static func isClaude(_ pid: pid_t) -> Bool {
        guard let name = name(pid) else { return false }
        if name == "claude" { return true }
        guard ["node", "bun"].contains(name) else { return false }
        return arguments(pid).prefix(3).contains { $0.hasSuffix("/claude") || $0 == "claude" || $0.contains("claude-code") }
    }
}
