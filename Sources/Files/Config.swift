import AppKit
import CryptoKit
import UniformTypeIdentifiers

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
    var archivesAsFolders = true
    var optionAsMeta = true
    var shellIntegration = true
    var claudeCommand = "claude"
    var bankColumns = 8
    var buttons: [Command] = []
    var hotkeys: [Command] = []
    var filetypes: [FileType] = []

    /// Opus-style filetypes: what double-click, middle-click and drop-onto do
    /// for matching files, plus extra context-menu actions.
    struct FileType {
        var name: String
        var globs: [String]
        var types: [UTType]
        var magic: [[UInt8]]
        var open: String?
        var middle: String?
        var drop: String?
        var run: RunMode
        var actions: [Command] = []

        func matches(_ url: URL, type: UTType?) -> Bool {
            let name = url.lastPathComponent
            if globs.contains(where: { fnmatch($0, name, FNM_CASEFOLD) == 0 }) { return true }
            if let type, types.contains(where: { type.conforms(to: $0) }) { return true }
            guard !magic.isEmpty, let handle = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? handle.close() }
            let head = [UInt8]((try? handle.read(upToCount: magic.map(\.count).max() ?? 0)) ?? Data())
            return magic.contains { head.starts(with: $0) }
        }
    }

    /// The first filetype in config order that matches wins.
    func filetype(for url: URL, type: UTType?) -> FileType? {
        filetypes.first { $0.matches(url, type: type) }
    }

    static var current = Config()

    init() {}

    init(toml text: String) throws {
        let root = try TOML.parse(text)
        let general = root["general"] as? [String: Any] ?? [:]
        terminalApp = general["terminal"] as? String ?? terminalApp
        foldersFirst = general["folders_first"] as? Bool ?? foldersFirst
        terminalFollows = general["terminal_follows"] as? Bool ?? terminalFollows
        archivesAsFolders = general["archives_as_folders"] as? Bool ?? archivesAsFolders
        optionAsMeta = general["option_as_meta"] as? Bool ?? optionAsMeta
        shellIntegration = general["shell_integration"] as? Bool ?? shellIntegration
        claudeCommand = general["claude_command"] as? String ?? claudeCommand
        bankColumns = max(1, (root["bank"] as? [String: Any])?["columns"] as? Int ?? bankColumns)
        buttons = try Self.commands(root["button"], table: "button")
        hotkeys = try Self.commands(root["hotkey"], table: "hotkey")
        filetypes = try Self.filetypes(root["filetype"])

        for (index, entry) in (root["action"] as? [[String: Any]] ?? []).enumerated() {
            guard let typeName = entry["filetype"] as? String,
                  let typeIndex = filetypes.firstIndex(where: { $0.name == typeName }) else {
                throw ConfigError("action #\(index + 1): filetype must name one of the [[filetype]] entries")
            }
            filetypes[typeIndex].actions += try Self.commands([entry], table: "action")
        }
    }

    private static func filetypes(_ value: Any?) throws -> [FileType] {
        guard let value else { return [] }
        guard let tables = value as? [[String: Any]] else { throw ConfigError("use [[filetype]] for filetypes") }
        return try tables.enumerated().map { index, entry in
            let label = "filetype #\(index + 1)"
            guard let name = entry["name"] as? String else { throw ConfigError("\(label) has no name") }
            func strings(_ key: String) throws -> [String] {
                guard let raw = entry[key] else { return [] }
                if let single = raw as? String { return [single] }
                guard let list = raw as? [Any], let strings = list as? [String] else {
                    throw ConfigError("\(name): \(key) must be a string or a list of strings")
                }
                return strings
            }
            let types = try strings("uti").map { id -> UTType in
                guard let type = UTType(id) else { throw ConfigError("\(name): unknown UTI '\(id)'") }
                return type
            }
            let magic = try strings("magic").map { hex -> [UInt8] in
                let digits = hex.filter { !$0.isWhitespace }
                guard digits.count % 2 == 0, !digits.isEmpty else { throw ConfigError("\(name): bad magic '\(hex)'") }
                return try stride(from: 0, to: digits.count, by: 2).map { offset in
                    let start = digits.index(digits.startIndex, offsetBy: offset)
                    guard let byte = UInt8(digits[start...digits.index(after: start)], radix: 16) else {
                        throw ConfigError("\(name): bad magic '\(hex)'")
                    }
                    return byte
                }
            }
            let runName = entry["run"] as? String ?? "background"
            guard let run = RunMode(rawValue: runName) else { throw ConfigError("\(name): unknown run mode '\(runName)'") }
            let filetype = FileType(name: name, globs: try strings("match"), types: types, magic: magic,
                                    open: entry["open"] as? String, middle: entry["middle"] as? String,
                                    drop: entry["drop"] as? String, run: run)
            if filetype.globs.isEmpty && filetype.types.isEmpty && filetype.magic.isEmpty {
                throw ConfigError("\(name): needs at least one of match, uti or magic")
            }
            return filetype
        }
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
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Write the default on first run, and upgrade it in place as long as the
        // user has never edited it (it still matches the default we last wrote).
        let existing = try? String(contentsOf: file, encoding: .utf8)
        let lastWritten = UserDefaults.standard.string(forKey: "configDefaultHash")
        if existing == nil || (existing.map(hash) == lastWritten && existing != defaultConfig) {
            if (try? defaultConfig.write(to: file, atomically: true, encoding: .utf8)) != nil {
                UserDefaults.standard.set(hash(defaultConfig), forKey: "configDefaultHash")
            }
        }
        // Always-current reference copy, so new defaults can be diffed and merged in.
        try? defaultConfig.write(to: directory.appendingPathComponent("config.default.toml"), atomically: true, encoding: .utf8)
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

    private static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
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
# config.default.toml next to this file always holds the latest defaults.
#
# A command is either a built-in or a shell command. Shell commands run in your
# login shell ($SHELL -l -c) with the SOURCE folder as working directory.
#
# Placeholders (paths are shell-quoted for you; don't add quotes around them):
#   {f}  each selected path; the command runs once per file
#   {F}  all selected paths; the command runs once
#   {o}  each selected name, without folder  {O}  all selected names
#   {s}  SOURCE folder                        {d}  DEST folder
#   {t}  the file dropped onto (filetype `drop` commands only)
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
#   Copy  Move  CopyAs  MoveAs  Rename  MakeDir  Trash  Delete  Open  View  CopyPath
#   Properties  Terminal  TerminalPane  Swap  SameDir  Refresh  ToggleHidden  Parent  Home
#   Compare (colour both listers, select what's new/newer)  Sync (recursive, with preview)
#   Connect [host:path | smb://host/share]  (no argument asks)  Eject
#   Download  Evict  (cloud folders: download now / remove download)
#   Go <path>  Select <glob;glob>  Deselect <glob>  SelectAll  SelectNone  Invert
#   Claude (selection as @-references in Claude Code, in the terminal pane)  NewTab

[general]
terminal = "Terminal"     # app for the Terminal command: "Ghostty", "iTerm", "kitty", ...
folders_first = true
terminal_follows = true   # embedded terminal and SOURCE lister follow each other's cd
option_as_meta = true     # Option is Meta in the terminal (false: Option types special characters)
shell_integration = true  # prompt marks in the terminal: jump between prompts, copy last output
claude_command = "claude" # what Ask Claude (shift+cmd+A) starts
archives_as_folders = true  # Return/double-click goes into zip, tar, 7z, iso, ... (read-only)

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
label = "Compare"
command = "Compare"
right = "Sync"
key = "F9"

[[button]]
label = "View"
command = "View"          # open in View (separate app), which steps through the folder
right = "Properties"
key = "shift+F3"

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

[[hotkey]]
command = "Sync"
key = "shift+F9"

# Filetypes decide what happens to matching files (folders are never matched).
# The first matching filetype wins. Match on any of:
#   match = glob(s) on the name     uti = type(s) like "public.image"
#   magic = hex prefix(es) of the file contents, e.g. "89504E47"
#
# open   = double-click / Return (default: the system's default app)
# middle = middle-click             (default: same as double-click)
# drop   = files dropped onto it; {F} is the dropped files, {t} this file
# run    = how those three run (see above)
# [[action]] entries with a matching `filetype` show up in the context menu.

[[filetype]]
name = "Text"
match = ["*.txt", "*.md", "*.toml", "*.conf", "*.cfg", "*.ini", "*.log", "Makefile", "Dockerfile", ".*rc"]
uti = ["public.source-code", "public.script", "public.json", "public.yaml", "public.xml"]
middle = "${EDITOR:-vi} {F}"
run = "terminal"

[[action]]
filetype = "Text"
label = "Edit in $EDITOR"
command = "${EDITOR:-vi} {F}"
run = "terminal"

[[action]]
filetype = "Text"
label = "Line Count"
command = "wc -l {F}"
run = "output"

[[filetype]]
name = "Zip"
match = ["*.zip"]
magic = "504B0304"
middle = "ditto -x -k {f} {d}"

[[action]]
filetype = "Zip"
label = "Extract Here"
command = "ditto -x -k {f} {s}"

[[action]]
filetype = "Zip"
label = "Extract to Dest"
command = "ditto -x -k {f} {d}"

[[action]]
filetype = "Zip"
label = "List Contents"
command = "unzip -l {f}"
run = "output"

[[filetype]]
name = "Tarball"
match = ["*.tar", "*.tar.gz", "*.tgz", "*.tar.bz2", "*.tbz2", "*.tar.xz", "*.txz", "*.tar.zst"]
middle = "tar -xf {f} -C {d}"

[[action]]
filetype = "Tarball"
label = "Extract Here"
command = "tar -xf {f} -C {s}"

[[action]]
filetype = "Tarball"
label = "Extract to Dest"
command = "tar -xf {f} -C {d}"

[[action]]
filetype = "Tarball"
label = "List Contents"
command = "tar -tvf {f}"
run = "output"

[[filetype]]
name = "Image"
uti = ["public.image"]

[[action]]
filetype = "Image"
label = "Convert to JPEG → Dest"
command = "sips -s format jpeg {f} --out {d}/{o}.jpg"

[[action]]
filetype = "Image"
label = "Image Info"
command = "sips -g all {F}"
run = "output"
"""#
}
