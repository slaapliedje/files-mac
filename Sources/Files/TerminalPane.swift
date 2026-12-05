import AppKit
import SwiftTerm

/// An embedded shell. While it sits at its prompt it can follow the SOURCE
/// lister (we type `cd` for it), and the lister follows any `cd` typed in it
/// (we poll the shell's working directory, so this works with any shell).
final class TerminalPane: NSView, LocalProcessTerminalViewDelegate {
    let terminal = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 220))
    var onDirectoryChange: ((URL) -> Void)?
    var onExit: (() -> Void)?

    private var timer: Timer?
    private var lastDirectory: String?
    private var startedAt = Date.distantPast

    override init(frame: NSRect) {
        super.init(frame: frame)
        terminal.processDelegate = self
        terminal.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        terminal.translatesAutoresizingMaskIntoConstraints = false
        addSubview(terminal)
        NSLayoutConstraint.activate([
            terminal.leadingAnchor.constraint(equalTo: leadingAnchor),
            terminal.trailingAnchor.constraint(equalTo: trailingAnchor),
            terminal.topAnchor.constraint(equalTo: topAnchor),
            terminal.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    // SwiftTerm starts with the dynamic text colours, but turns the background into
    // a fixed colour before the view is in a window (so in light mode), while text
    // is drawn in the window's appearance: white on white in dark mode. Resolve
    // both for the actual appearance, and again whenever it changes.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        var foreground = NSColor.black, background = NSColor.white
        effectiveAppearance.performAsCurrentDrawingAppearance {
            foreground = NSColor.textColor.usingColorSpace(.sRGB) ?? foreground
            background = NSColor.textBackgroundColor.usingColorSpace(.sRGB) ?? background
        }
        terminal.nativeForegroundColor = foreground
        terminal.nativeBackgroundColor = background
        terminal.needsDisplay = true
    }

    var isRunning: Bool { terminal.process?.running ?? false }

    func start(in directory: URL) {
        guard !isRunning else { return }
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["TERM_PROGRAM"] = "MMGA-Files"
        environment["LANG"] = environment["LANG"] ?? "en_US.UTF-8"
        let shell = environment["SHELL"] ?? "/bin/zsh"
        terminal.startProcess(executable: shell, args: ["-l"],
                              environment: environment.map { "\($0.key)=\($0.value)" },
                              currentDirectory: directory.path)
        startedAt = Date()
        lastDirectory = Self.realPath(directory.path)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
    }

    func terminate() {
        timer?.invalidate()
        timer = nil
        guard isRunning else { return }
        kill(terminal.process.shellPid, SIGHUP)
    }

    /// True when the shell itself, not a program it launched, owns the terminal.
    var isIdle: Bool {
        guard isRunning else { return false }
        let fd = terminal.process.childfd
        return fd >= 0 && tcgetpgrp(fd) == terminal.process.shellPid
    }

    private var shellDirectory: String? {
        guard isRunning else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(terminal.process.shellPid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: info.pvi_cdir.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func type(_ line: String) {
        // ⌃E ⌃U clears whatever is on the prompt line first.
        terminal.send(data: ArraySlice(Array(("\u{05}\u{15}" + line + "\r").utf8)))
    }

    /// cd the shell to `directory` if it's idle and somewhere else.
    func follow(_ directory: URL) {
        guard Config.current.terminalFollows, isIdle else { return }
        let target = Self.realPath(directory.path)
        guard shellDirectory != target else { return }
        lastDirectory = target
        // The leading space keeps it out of history with HIST_IGNORE_SPACE/ignorespace.
        type(" cd -- \(shellQuote(directory.path))")
    }

    /// Types a command into the shell, in `directory`. Returns false if the
    /// shell is busy running something else.
    func run(_ command: String, in directory: URL) -> Bool {
        if !isRunning { start(in: directory) }
        let justStarted = Date().timeIntervalSince(startedAt) < 2
        guard justStarted || isIdle else { return false }
        var line = command
        if !justStarted, shellDirectory != Self.realPath(directory.path) {
            line = "cd -- \(shellQuote(directory.path)) && \(command)"
        }
        type(line)
        return true
    }

    private func poll() {
        guard isIdle, let directory = shellDirectory, directory != lastDirectory else { return }
        lastDirectory = directory
        if Config.current.terminalFollows { onDirectoryChange?(URL(fileURLWithPath: directory)) }
    }

    // MARK: - LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        timer?.invalidate()
        timer = nil
        onExit?()
    }
}
