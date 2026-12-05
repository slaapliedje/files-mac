import AppKit

func shellQuote(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
}

/// Wraps a config command so it can ride on a menu item or button.
final class CommandBox: NSObject {
    let command: String
    let run: Config.RunMode
    init(_ command: String, _ run: Config.RunMode) {
        self.command = command
        self.run = run
    }
}

enum Placeholders {
    private static let pattern = try! NSRegularExpression(pattern: #"\{(f|F|o|O|s|d|t|Rs:[^}]*)\}"#)
    private static let selectionTokens: Set<String> = ["f", "F", "o", "O"]

    static func usesSelection(_ template: String) -> Bool {
        let text = template as NSString
        return pattern.matches(in: template, range: NSRange(location: 0, length: text.length))
            .contains { selectionTokens.contains(text.substring(with: $0.range(at: 1))) }
    }

    /// Returns one command per selected file if the template uses {f} or {o},
    /// otherwise a single command. Returns nil if the template needs a
    /// selection, DEST or drop target that isn't there, or if a prompt is cancelled.
    static func expand(_ template: String, selection: [URL], source: URL, dest: URL?, target: URL? = nil,
                       quoted: Bool, ask: (_ title: String, _ defaultValue: String) -> String?) -> [String]? {
        let text = template as NSString
        let matches = pattern.matches(in: template, range: NSRange(location: 0, length: text.length))
        let tokens = matches.map { text.substring(with: $0.range(at: 1)) }
        if selection.isEmpty, tokens.contains(where: selectionTokens.contains) { return nil }
        if dest == nil && tokens.contains("d") || target == nil && tokens.contains("t") { return nil }

        var answers: [String: String] = [:]
        for token in tokens where token.hasPrefix("Rs:") && answers[token] == nil {
            let spec = token.dropFirst(3).split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let title = spec.first.map(String.init) ?? ""
            guard let answer = ask(title.isEmpty ? "Input" : title, spec.count > 1 ? String(spec[1]) : "") else {
                return nil
            }
            answers[token] = answer
        }

        let quote: (String) -> String = quoted ? shellQuote : { $0 }
        let perFile = tokens.contains("f") || tokens.contains("o")
        let files: [URL?] = perFile ? selection : [nil]
        return files.map { file in
            var result = ""
            var position = 0
            for (match, token) in zip(matches, tokens) {
                result += text.substring(with: NSRange(location: position, length: match.range.location - position))
                switch token {
                case "f": result += quote(Remote.display(file!))
                case "o": result += quote(file!.lastPathComponent)
                case "F": result += selection.map { quote(Remote.display($0)) }.joined(separator: " ")
                case "O": result += selection.map { quote($0.lastPathComponent) }.joined(separator: " ")
                case "s": result += quote(Remote.display(source))
                case "d": result += quote(Remote.display(dest!))
                case "t": result += quote(Remote.display(target!))
                default: result += quote(answers[token] ?? "")
                }
                position = match.range.location + match.range.length
            }
            return result + text.substring(from: position)
        }
    }
}

/// Runs config commands: built-ins by name, anything else through the shell.
extension MainWindowController {
    private typealias Builtin = (MainWindowController, String) -> Void

    private static let builtins: [String: Builtin] = [
        "copy": { w, _ in w.copyToDest(nil) },
        "move": { w, _ in w.moveToDest(nil) },
        "copyas": { w, name in w.transferAs(.copy, name) },
        "moveas": { w, name in w.transferAs(.move, name) },
        "rename": { w, _ in w.source.rename(nil) },
        "makedir": { w, name in name.isEmpty ? w.source.newFolder(nil) : w.source.createFolder(name) },
        "trash": { w, _ in w.source.trashSelection(nil) },
        "delete": { w, _ in w.source.deleteSelection(nil) },
        "open": { w, _ in w.source.openSelection(nil) },
        "view": { w, _ in w.source.viewSelection(nil) },
        "copypath": { w, _ in w.source.copyPath(nil) },
        "properties": { w, _ in w.source.showProperties(nil) },
        "terminal": { w, _ in w.openTerminal(nil) },
        "terminalpane": { w, _ in w.toggleTerminal(nil) },
        "claude": { w, _ in w.askClaude(nil) },
        "newtab": { w, _ in w.newTerminalTab(nil) },
        "swap": { w, _ in w.swapListers(nil) },
        "compare": { w, _ in w.compareListers(nil) },
        "eject": { w, _ in w.ejectVolume(nil) },
        "download": { w, _ in w.source.downloadNow(nil) },
        "evict": { w, _ in w.source.removeDownload(nil) },
        "connect": { w, text in text.isEmpty ? w.source.connectToServer(nil) : w.source.go(toTyped: text) },
        "sync": { w, _ in w.openSync(nil) },
        "samedir": { w, _ in w.sameDirectoryInDest(nil) },
        "refresh": { w, _ in w.source.reload(); w.dest?.reload() },
        "togglehidden": { _, _ in Prefs.showHidden.toggle() },
        "parent": { w, _ in w.source.goUp(nil) },
        "home": { w, _ in w.source.goHome(nil) },
        "go": { w, path in w.source.go(toTyped: path) },
        "select": { w, glob in w.source.select(matching: glob, select: true) },
        "deselect": { w, glob in w.source.select(matching: glob, select: false) },
        "selectall": { w, _ in w.source.table.selectAll(nil) },
        "selectnone": { w, _ in w.source.table.deselectAll(nil) },
        "invert": { w, _ in w.source.invertSelection() },
    ]

    static func isBuiltin(_ command: String, named name: String) -> Bool {
        command.trimmingCharacters(in: .whitespaces).prefix { !$0.isWhitespace }.lowercased() == name
    }

    /// `selection` overrides the SOURCE selection (filetype actions, drops);
    /// `target` is the file something was dropped onto.
    func run(_ command: String, mode: Config.RunMode, selection: [URL]? = nil, target: URL? = nil) {
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        let name = String(trimmed.prefix { !$0.isWhitespace })
        if let builtin = Self.builtins[name.lowercased()] {
            let argument = String(trimmed.dropFirst(name.count)).trimmingCharacters(in: .whitespaces)
            guard let expanded = expand(argument, quoted: false) else { return }
            builtin(self, expanded.first ?? "")
            return
        }
        // Archive entries and remote files reach commands as local copies.
        let chosen = selection ?? source.selectedURLs
        if Placeholders.usesSelection(trimmed), chosen.contains(where: VirtualFiles.isVirtual) {
            source.withRealURLs(chosen) { [weak self] urls in
                self?.run(command, mode: mode, selection: urls, target: target)
            }
            return
        }
        guard let invocations = expand(trimmed, quoted: true, selection: selection, target: target) else { return }
        let directory = source.realDirectory
        for invocation in invocations {
            switch mode {
            case .terminal:
                showTerminal(focus: true)
                if !terminalPane.run(invocation, in: directory) { runExternal(invocation, in: directory) }
            case .external:
                runExternal(invocation, in: directory)
            case .background, .output:
                runShell(invocation, in: directory, showOutput: mode == .output)
            }
        }
    }

    private func transferAs(_ kind: FileOperations.Kind, _ name: String) {
        let urls = source.selectedURLs
        guard urls.count == 1, let dest else { return NSSound.beep() }
        let verb = kind == .copy ? "Copy" : "Move"
        guard let newName = name.isEmpty
                ? source.prompt("\(verb) As", message: "New name in \(dest.directory.path):",
                                defaultValue: urls[0].lastPathComponent)
                : name else { return }
        FileOperations.shared.enqueue(kind, urls, to: dest.directory, as: newName)
    }

    /// Expands placeholders against the current SOURCE/DEST; nil if cancelled.
    func expand(_ template: String, quoted: Bool, selection: [URL]? = nil, target: URL? = nil) -> [String]? {
        let result = Placeholders.expand(
            template, selection: selection ?? source.selectedURLs, source: source.directory,
            dest: dest?.directory, target: target,
            quoted: quoted, ask: { [source] title, defaultValue in
                source.prompt(title, message: "", defaultValue: defaultValue)
            })
        if result == nil { NSSound.beep() }
        return result
    }

    // MARK: - Running shell commands

    private static var loginShell: String { ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh" }

    private func runShell(_ command: String, in directory: URL, showOutput: Bool) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.loginShell)
        process.arguments = ["-l", "-c", command]
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        let output = showOutput ? OutputWindowController.open(title: command) : nil
        let buffer = OutputBuffer()
        let reader = pipe.fileHandleForReading
        reader.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            DispatchQueue.main.async {
                buffer.data.append(data)
                output?.append(data)
            }
        }
        process.terminationHandler = { process in
            DispatchQueue.main.async {
                reader.readabilityHandler = nil
                if let rest = try? reader.readToEnd(), !rest.isEmpty {
                    buffer.data.append(rest)
                    output?.append(rest)
                }
                let status = process.terminationStatus
                output?.finish(status: status)
                if output == nil && status != 0 {
                    let alert = NSAlert()
                    alert.messageText = "Command failed (exit \(status))"
                    let text = String(decoding: buffer.data.suffix(4000), as: UTF8.self)
                    alert.informativeText = command + (text.isEmpty ? "" : "\n\n" + text)
                    alert.runModal()
                }
                NotificationCenter.default.post(name: FileOperations.didFinish, object: nil)
            }
        }
        do {
            try process.run()
        } catch {
            reader.readabilityHandler = nil
            NSAlert(error: error).runModal()
        }
    }

    /// Opens an interactive ssh session in `path` in the external terminal.
    func runSSHTerminal(_ host: RemoteHost, _ path: String) {
        let remote = "cd -- \(shellQuote(path)) && exec \"$SHELL\" -l"
        var command = "ssh -t"
        if let port = host.port { command += " -p \(port)" }
        command += " -- \(shellQuote(host.destination)) \(shellQuote(remote))"
        runExternal(command, in: URL(fileURLWithPath: NSHomeDirectory()))
    }

    /// Runs `command` in a new window of the configured terminal app, leaving
    /// an interactive shell behind so the output stays readable.
    private func runExternal(_ command: String, in directory: URL) {
        let script = FileManager.default.temporaryDirectory
            .appendingPathComponent("files-\(UUID().uuidString.prefix(8)).command")
        let body = """
        #!/bin/sh
        rm -f \(shellQuote(script.path))
        cd \(shellQuote(directory.path)) || exit 1
        \(shellQuote(Self.loginShell)) -l -c \(shellQuote(command))
        exec \(shellQuote(Self.loginShell)) -l

        """
        do {
            try body.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = ["-a", Config.current.terminalApp, script.path]
            try open.run()
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

private final class OutputBuffer {
    var data = Data()
}

/// A window showing a command's combined stdout/stderr as it arrives.
final class OutputWindowController: NSWindowController, NSWindowDelegate {
    private static var open: Set<OutputWindowController> = []
    private var textView: NSTextView!

    static func open(title: String) -> OutputWindowController {
        let controller = OutputWindowController(title: title)
        open.insert(controller)
        controller.showWindow(nil)
        return controller
    }

    private init(title: String) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 440),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self

        let scroll = NSTextView.scrollableTextView()
        let textView = scroll.documentView as! NSTextView
        textView.isEditable = false
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 6, height: 6)
        window.contentView = scroll
        window.center()
        self.textView = textView
    }

    required init?(coder: NSCoder) { fatalError() }

    func append(_ data: Data) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor.textColor,
        ]
        textView.textStorage?.append(NSAttributedString(string: String(decoding: data, as: UTF8.self),
                                                        attributes: attributes))
        textView.scrollToEndOfDocument(nil)
    }

    func finish(status: Int32) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .bold),
            .foregroundColor: status == 0 ? NSColor.secondaryLabelColor : NSColor.systemRed,
        ]
        textView.textStorage?.append(NSAttributedString(string: "\n[exit \(status)]\n", attributes: attributes))
        textView.scrollToEndOfDocument(nil)
    }

    func windowWillClose(_ notification: Notification) {
        Self.open.remove(self)
    }
}
