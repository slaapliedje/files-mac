import AppKit
import SwiftTerm

/// SwiftTerm's view plus what Files needs from it:
/// - watches the output for agent signals (BEL, OSC 9 / 777 / 99 notifications,
///   OSC 9;4 progress) and shell-integration marks (OSC 133), keeping the output
///   of the last command;
/// - ⌘-click on a path or link opens it (paths in Files/View, links in the browser);
/// - files dropped on it are typed as quoted paths;
/// - Shift-Return is a newline for Claude Code;
/// - colours follow the window's light/dark appearance.
final class FilesTerminalView: LocalProcessTerminalView {
    weak var session: TerminalSession?
    private(set) var lastOutput = ""
    private var keyMonitor: Any?
    private var oscObservation: TerminalOscObservation?
    /// Absolute row where the running command's output began (OSC 133;C).
    nonisolated(unsafe) private var outputStartRow: Int?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
        // SwiftTerm hands us copies of OSC sequences without changing how it
        // handles them (on its own queue, in order).
        oscObservation = observeOscEvents { [weak self] event in self?.oscEvent(event) }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    // MARK: - Output and input

    nonisolated private func oscEvent(_ event: TerminalOscEvent) {
        let body = String(decoding: event.payload, as: UTF8.self)
        guard let signal = OutputSignal.parse(code: event.code, body: body) else { return }
        switch signal {
        case .commandStarted:
            // Event rows are on-screen rows; anchor them while they're current.
            if let top = terminalContentSnapshot(region: .viewport)?.liveTopRow { outputStartRow = top + event.cursor.row }
        case .commandFinished:
            guard let start = outputStartRow, let snapshot = terminalContentSnapshot(region: .history(maximumScrollbackRows: 20000)) else { return }
            outputStartRow = nil
            let end = snapshot.liveTopRow + event.cursor.row
            let text = snapshot.rows.filter { $0.absoluteRow >= start && $0.absoluteRow < end }
                .map { $0.text.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
                .joined(separator: "\n")
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.lastOutput = text.isEmpty ? "" : text + "\n" }
            }
        case .notification(let text):
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.session?.attentionRequested(text) } }
        case .progress(let value):
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.session?.progressChanged(value) } }
        }
    }

    override func bell(source: Terminal) {
        super.bell(source: source)
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.session?.attentionRequested("") } }
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        session?.userTyped()
        super.send(source: source, data: data)
    }

    // MARK: - Links and paths

    override func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let url = URL(string: link), let scheme = url.scheme?.lowercased(), scheme != "file", scheme.count > 1 {
            NSWorkspace.shared.open(url)
            return
        }
        guard let (file, line) = resolvePath(link) else { NSSound.beep(); return }
        session?.pane?.onOpenPath?(file, line)
    }

    /// "src/a.swift:42:7", "~/notes.txt", "file:///tmp/x", "./build/" -> an existing file and line.
    func resolvePath(_ text: String) -> (URL, Int?)? {
        var path = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`()[]<>,;"))
        if let url = URL(string: path), url.isFileURL { path = url.path }
        var line: Int?
        // Trailing :line or :line:column, as compilers and Claude print them.
        let parts = path.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count >= 2, let number = Int(parts[parts.count - 1]) {
            if parts.count >= 3, let earlier = Int(parts[parts.count - 2]) {
                line = earlier
                path = parts.dropLast(2).joined(separator: ":")
            } else {
                line = number
                path = parts.dropLast().joined(separator: ":")
            }
        }
        path = (path as NSString).expandingTildeInPath
        if !path.hasPrefix("/") {
            guard let base = session?.currentDirectory else { return nil }
            path = (base as NSString).appendingPathComponent(path)
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return (url, line)
    }

    // MARK: - Drag and drop

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                              options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        send(txt: urls.map { shellQuote($0.path) }.joined(separator: " ") + " ")
        window?.makeFirstResponder(self)
        return true
    }

    // MARK: - Keys

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
        if window != nil, keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.window?.firstResponder === self else { return event }
                return self.shiftReturn(event) ? nil : event
            }
        }
    }

    /// Shift-Return inserts a newline in Claude Code's prompt (it sends what
    /// Option-Return does, ESC CR). Elsewhere it stays an ordinary Return.
    private func shiftReturn(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
        guard event.keyCode == 36 || event.keyCode == 76, flags == .shift, session?.agentForeground == true else { return false }
        // An app that asked for the kitty keyboard protocol gets real Shift-Return from SwiftTerm.
        if terminalContentSnapshot(region: .viewport)?.inputState.keyboardEnhancementFlags.isEmpty == false { return false }
        send(txt: "\u{1b}\r")
        return true
    }

    // MARK: - Colours

    // SwiftTerm starts with the dynamic text colours, but turns the background into
    // a fixed colour before the view is in a window (so in light mode), while text
    // is drawn in the window's appearance: white on white in dark mode. Resolve
    // both for the actual appearance, and again whenever it changes.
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
        nativeForegroundColor = foreground
        nativeBackgroundColor = background
        needsDisplay = true
    }
}

/// The OSC sequences Files reacts to.
enum OutputSignal: Equatable {
    case notification(String)   // OSC 9, OSC 777;notify, OSC 99 (kitty)
    case progress(Int?)         // OSC 9;4 (nil: no bar). SwiftTerm draws the bar itself.
    case commandStarted         // OSC 133;C
    case commandFinished        // OSC 133;D

    static func parse(code: Int, body: String) -> OutputSignal? {
        switch code {
        case 9:
            guard body.hasPrefix("4;") else { return .notification(body) }
            // OSC 9;4;state;percent  (0 clear, 1 set, 2 error, 3 indeterminate, 4 paused)
            let fields = body.split(separator: ";").map(String.init)
            let state = fields.count > 1 ? Int(fields[1]) ?? 0 : 0
            return .progress(state == 0 || state == 3 ? nil : fields.count > 2 ? Int(fields[2]) : nil)
        case 777:
            let fields = body.split(separator: ";", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard fields.first == "notify" else { return nil }
            return .notification(fields.dropFirst().filter { !$0.isEmpty }.joined(separator: ": "))
        case 99:
            guard let split = body.firstIndex(of: ";") else { return nil }
            return .notification(String(body[body.index(after: split)...]))
        case 133:
            switch body.first {
            case "C": return .commandStarted
            case "D": return .commandFinished
            default: return nil
            }
        default:
            return nil
        }
    }
}
