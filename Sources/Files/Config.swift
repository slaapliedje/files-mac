import AppKit

/// Everything user-definable lives in ~/.config/mmga-files/config.toml.
struct Config {
    enum RunMode: String {
        /// Run silently; show stderr if it fails.
        case background
        /// Show output in a window.
        case output
        /// Type into the embedded terminal.
        case terminal
        /// Run in a new window of the configured terminal app.
        case external
    }

    struct Command {
        var label: String
        var command: String
        var rightCommand: String?
        var key: KeyBinding?
        var run: RunMode
    }

    var terminalApp = "Terminal"
    var foldersFirst = true
    var terminalFollows = true
    var bankColumns = 8
    var buttons: [Command] = []
    var hotkeys: [Command] = []

    static var current = Config()

    init() {}

    init(toml text: String) throws {
        let root = try TOML.parse(text)
        let general = root["general"] as? [String: Any] ?? [:]
        terminalApp = general["terminal"] as? String ?? terminalApp
        foldersFirst = general["folders_first"] as? Bool ?? foldersFirst
        terminalFollows = general["terminal_follows"] as? Bool ?? terminalFollows
        bankColumns = max(1, (root["bank"] as? [String: Any])?["columns"] as? Int ?? bankColumns)
        buttons = try Self.commands(root["button"], table: "button")
        hotkeys = try Self.commands(root["hotkey"], table: "hotkey")
    }

    private static func commands(_ value: Any?, table: String) throws -> [Command] {
        guard let value else { return [] }
        guard let tables = value as? [[String: Any]] else { throw ConfigError("use [[\(table)]] for \(table)s") }
        return try tables.enumerated().map { index, entry in
            let name = "\(table) #\(index + 1)"
            guard let command = entry["command"] as? String else { throw ConfigError("\(name) has no command") }
            let runName = entry["run"] as? String ?? "background"
            guard let run = RunMode(rawValue: runName) else { throw ConfigError("\(name): unknown run mode '\(runName)'") }
            var key: KeyBinding?
            if let keyText = entry["key"] as? String {
                guard let parsed = KeyBinding(keyText) else { throw ConfigError("\(name): can't parse key '\(keyText)'") }
                key = parsed
            }
            return Command(label: entry["label"] as? String ?? command, command: command,
                           rightCommand: entry["right"] as? String, key: key, run: run)
        }
    }
}

struct ConfigError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A key like "F5", "shift+F8", "cmd+e" or "ctrl+alt+return", as a menu key equivalent.
struct KeyBinding {
    let equivalent: String
    let modifiers: NSEvent.ModifierFlags
    let display: String

    init?(_ text: String) {
        var parts = text.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let keyName = parts.popLast(), !keyName.isEmpty else { return nil }
        var modifiers: NSEvent.ModifierFlags = []
        for part in parts {
            switch part {
            case "ctrl", "control": modifiers.insert(.control)
            case "alt", "opt", "option": modifiers.insert(.option)
            case "shift": modifiers.insert(.shift)
            case "cmd", "command": modifiers.insert(.command)
            default: return nil
            }
        }
        // Always shown in the standard macOS order, whatever order they were typed in.
        let symbols = [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
            .filter { modifiers.contains($0.0) }.map(\.1).joined()
        let named: [String: (Int, String)] = [
            "return": (0x0D, "↩"), "enter": (0x0D, "↩"), "tab": (0x09, "⇥"), "space": (0x20, "Space"),
            "backspace": (0x08, "⌫"), "delete": (NSDeleteFunctionKey, "⌦"), "escape": (0x1B, "⎋"),
            "up": (NSUpArrowFunctionKey, "↑"), "down": (NSDownArrowFunctionKey, "↓"),
            "left": (NSLeftArrowFunctionKey, "←"), "right": (NSRightArrowFunctionKey, "→"),
            "home": (NSHomeFunctionKey, "↖"), "end": (NSEndFunctionKey, "↘"),
            "pageup": (NSPageUpFunctionKey, "⇞"), "pagedown": (NSPageDownFunctionKey, "⇟"),
        ]
        if keyName.first == "f", let n = Int(keyName.dropFirst()), (1...20).contains(n) {
            equivalent = String(Character(UnicodeScalar(NSF1FunctionKey + n - 1)!))
            display = symbols + "F\(n)"
        } else if let (code, symbol) = named[keyName] {
            equivalent = String(Character(UnicodeScalar(code)!))
            display = symbols + symbol
        } else if keyName.count == 1 {
            equivalent = keyName
            display = symbols + keyName.uppercased()
        } else {
            return nil
        }
        self.modifiers = modifiers
    }
}

/// Loads the config, writes the default on first run, and reloads on save.
enum ConfigStore {
    static let changed = Notification.Name("org.mmga.files.configChanged")
    static let directory = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".config/mmga-files")
    static let file = directory.appendingPathComponent("config.toml")

    private static var source: DispatchSourceFileSystemObject?
    private static var lastModified: Date?

    static func start() {
        if !FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? defaultConfig.write(to: file, atomically: true, encoding: .utf8)
        }
        load(reportErrors: true)
        watch()
    }

    static func load(reportErrors: Bool) {
        lastModified = modificationDate()
        do {
            let text = try String(contentsOf: file, encoding: .utf8)
            Config.current = try Config(toml: text)
        } catch {
            if reportErrors {
                let alert = NSAlert()
                alert.messageText = "Couldn't load config.toml"
                alert.informativeText = "\(error)\n\nKeeping the previous settings."
                alert.runModal()
            }
            if Config.current.buttons.isEmpty, let fallback = try? Config(toml: defaultConfig) {
                Config.current = fallback
            }
        }
        NotificationCenter.default.post(name: changed, object: nil)
        NotificationCenter.default.post(name: Prefs.changed, object: nil)
    }

    private static func modificationDate() -> Date? {
        (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// Editors usually save by replacing the file, so watch the directory.
    private static func watch() {
        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete],
                                                               queue: .main)
        source.setEventHandler {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                guard let date = modificationDate(), date != lastModified else { return }
                load(reportErrors: true)
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
    }

    static let defaultConfig = #"""
# Files configuration. Changes take effect as soon as you save.
#
# A command is either a built-in or a shell command. Shell commands run in your
# login shell ($SHELL -l -c) with the SOURCE folder as working directory.
#
# Placeholders (paths are shell-quoted for you; don't add quotes around them):
#   {f}  each selected path; the command runs once per file
#   {F}  all selected paths; the command runs once
#   {o}  each selected name, without folder  {O}  all selected names
#   {s}  SOURCE folder                        {d}  DEST folder
#   {Rs:Prompt}  ask for a string             {Rs:Prompt:default}  ...with a default
#
# run = "background"  run quietly; show errors if it fails (default)
#       "output"      show the output in a window
#       "terminal"    type it into the embedded terminal (F4)
#       "external"    run it in a new window of [general].terminal
#
# key = "F5", "shift+F8", "cmd+e", "ctrl+alt+x", "cmd+shift+return", ...
#
# Built-ins:
#   Copy  Move  CopyAs  MoveAs  Rename  MakeDir  Trash  Delete  Open  CopyPath
#   Terminal  TerminalPane  Swap  SameDir  Refresh  ToggleHidden  Parent  Home
#   Go <path>  Select <glob;glob>  Deselect <glob>  SelectAll  SelectNone  Invert

[general]
terminal = "Terminal"     # app for the Terminal command: "Ghostty", "iTerm", "kitty", ...
folders_first = true
terminal_follows = true   # embedded terminal and SOURCE lister follow each other's cd

[bank]
columns = 8

# Left-click runs `command`, right-click runs `right`.

[[button]]
label = "Rename"
command = "Rename"
key = "F2"

[[button]]
label = "Terminal"
command = "TerminalPane"
right = "Terminal"
key = "F4"

[[button]]
label = "Copy"
command = "Copy"
right = "CopyAs"
key = "F5"

[[button]]
label = "Move"
command = "Move"
right = "MoveAs"
key = "F6"

[[button]]
label = "MkDir"
command = "MakeDir"
key = "F7"

[[button]]
label = "Delete"
command = "Trash"
right = "Delete"
key = "F8"

[[button]]
label = "Swap"
command = "Swap"
key = "cmd+u"

[[button]]
label = "Same Dir"
command = "SameDir"
key = "cmd+="

[[button]]
label = "Select…"
command = "Select {Rs:Select files matching (glob; glob):*}"
right = "Deselect {Rs:Deselect files matching:*}"
key = "cmd+shift+s"

[[button]]
label = "Hidden"
command = "ToggleHidden"

[[button]]
label = "Size"
command = "du -sh {F}"
run = "output"

[[button]]
label = "Edit"
command = "${EDITOR:-vi} {F}"
run = "terminal"
key = "F3"

[[button]]
label = "Grep"
command = "grep -rn -- {Rs:Search for} {F}"
run = "output"

[[button]]
label = "Zip"
command = "zip -r {Rs:Archive name:archive}.zip {O}"
right = "zip -r {d}/{Rs:Archive name:archive}.zip {O}"

[[button]]
label = "Unzip → Dest"
command = "ditto -x -k {f} {d}"

[[button]]
label = "Diff"
command = "diff -ru {F}"
run = "output"

# Hotkeys work like buttons but don't take up space in the bank.

[[hotkey]]
command = "Delete"
key = "shift+F8"

[[hotkey]]
command = "Terminal"
key = "shift+F4"

[[hotkey]]
command = "Invert"
key = "cmd+i"
"""#
}
