import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    private var windows: [MainWindowController] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        Prefs.register()
        ArchiveCache.clear()
        RemoteCache.clear()
        NetworkBrowser.shared.start()
        ConfigStore.start()
        NSApp.mainMenu = buildMenu()
        // files --compare LEFT RIGHT: just the compare window, no listers or session.
        let arguments = CommandLine.arguments
        if let i = arguments.firstIndex(of: "--compare"), arguments.count > i + 2 {
            let url = { (path: String) in URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }
            FileCompareWindowController.compare(url(arguments[i + 1]), url(arguments[i + 2]))
            NSApp.activate()
            if let script = ProcessInfo.processInfo.environment["MMGA_COMPARE_TEST"] {   // for testing
                FileCompareWindowController.runTest(script)
            }
            return
        }
        NotificationCenter.default.addObserver(forName: ConfigStore.changed, object: nil, queue: .main) { [weak self] _ in
            self?.rebuildCommandsMenu()
        }
        rebuildCommandsMenu()
        NotificationCenter.default.addObserver(forName: MainWindowController.willClose, object: nil,
                                               queue: .main) { [weak self] note in
            self?.windows.removeAll { $0 === note.object as AnyObject }
        }
        for name in [Session.changed, NSWindow.didMoveNotification, NSWindow.didEndLiveResizeNotification,
                     MainWindowController.willClose] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleSessionSave()
            }
        }
        open(Session.load() ?? [Session.defaultLayout])
        NSApp.activate()
    }

    private var sessionSavePending = false

    /// Saved continuously (debounced), not just on quit, so a crash or
    /// force-quit doesn't lose the window set.
    private func scheduleSessionSave() {
        guard !sessionSavePending else { return }
        sessionSavePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.sessionSavePending = false
            // Closing the last window shouldn't wipe the session.
            if !self.windows.isEmpty { Session.save(self.currentLayouts) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if !windows.isEmpty { Session.save(currentLayouts) }
        SFTPPool.shared.closeAll()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if windows.isEmpty { open([Session.defaultLayout]) }
        return true
    }

    // MARK: - Windows and layouts

    /// Windows in front-to-back order, so a restored session stacks the same way.
    private var currentLayouts: [WindowLayout] {
        let order = NSApp.orderedWindows
        func rank(_ controller: MainWindowController) -> Int {
            order.firstIndex { $0 === controller.window } ?? .max
        }
        return windows.sorted { rank($0) < rank($1) }.map(\.layout)
    }

    private func open(_ layouts: [WindowLayout]) {
        // Open back to front so the first layout ends up frontmost.
        for layout in layouts.reversed() {
            let controller = MainWindowController(layout: layout)
            windows.append(controller)
            controller.showWindow(nil)
        }
    }

    private var currentDirectory: String {
        ListerRegistry.shared.source.map { Remote.storable($0.directory) } ?? NSHomeDirectory()
    }

    private func openCascaded(_ paths: [String]) {
        let controller = MainWindowController(layout: WindowLayout(frame: nil, paths: paths))
        if let front = NSApp.keyWindow, let window = controller.window {
            window.setFrameTopLeftPoint(window.cascadeTopLeft(from: NSPoint(x: front.frame.minX, y: front.frame.maxY)))
        }
        windows.append(controller)
        controller.showWindow(nil)
    }

    @objc func newDualWindow(_ sender: Any?) {
        let dest = ListerRegistry.shared.dest.map { Remote.storable($0.directory) } ?? NSHomeDirectory()
        openCascaded([currentDirectory, dest])
    }

    @objc func newSingleWindow(_ sender: Any?) {
        openCascaded([currentDirectory])
    }

    @objc func saveLayout(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Save Layout"
        alert.informativeText = "Saves every open window: its listers, folders, position and terminal."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: "")
        field.placeholderString = "Layout name"
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        Session.named[name] = currentLayouts
    }

    @objc func loadLayout(_ sender: NSMenuItem) {
        guard let layouts = Session.named[sender.title] else { return }
        windows.forEach { $0.close() }
        open(layouts)
    }

    @objc func deleteLayout(_ sender: NSMenuItem) {
        Session.named[sender.title] = nil
    }

    private let layoutsMenu = NSMenu(title: "Layouts")

    private let volumesMenu = NSMenu(title: "Volumes")
    private let cloudMenu = NSMenu(title: "Cloud Storage")

    @objc private func goToPlace(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL, let lister = ListerRegistry.shared.source else { return NSSound.beep() }
        lister.navigate(to: url)
    }

    private func fillPlaces(_ menu: NSMenu) {
        menu.removeAllItems()
        let places: [(String, URL, NSImage?)] = menu === volumesMenu
            ? Volumes.list().map { ($0.name, $0.url, $0.icon) }
            : CloudState.locations().map { ($0.name, $0.url, NSWorkspace.shared.icon(forFile: $0.url.path)) }
        for (name, url, icon) in places {
            let item = menu.addItem(withTitle: name, action: #selector(goToPlace(_:)), keyEquivalent: "")
            item.representedObject = url
            item.target = self
            icon?.size = NSSize(width: 16, height: 16)
            item.image = icon
        }
        if places.isEmpty { menu.addItem(withTitle: "None", action: nil, keyEquivalent: "").isEnabled = false }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === volumesMenu || menu === cloudMenu { return fillPlaces(menu) }
        guard menu === layoutsMenu else { return }
        menu.removeAllItems()
        menu.addItem(withTitle: "Save Layout…", action: #selector(saveLayout(_:)), keyEquivalent: "s").target = self
        let names = Session.named.keys.sorted()
        guard !names.isEmpty else { return }
        menu.addItem(.separator())
        for (index, name) in names.enumerated() {
            let item = menu.addItem(withTitle: name, action: #selector(loadLayout(_:)),
                                    keyEquivalent: index < 9 ? "\(index + 1)" : "")
            item.keyEquivalentModifierMask = [.command, .option]
            item.target = self
        }
        menu.addItem(.separator())
        let delete = NSMenu()
        for name in names {
            delete.addItem(withTitle: name, action: #selector(deleteLayout(_:)), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: "Delete Layout", action: nil, keyEquivalent: "").submenu = delete
    }

    // MARK: - Global commands

    @objc func editConfig(_ sender: Any?) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-t", ConfigStore.file.path]
        try? process.run()
    }

    @objc func reloadConfig(_ sender: Any?) {
        ConfigStore.load(reportErrors: true)
    }

    private let commandsMenu = NSMenu(title: "Commands")

    /// One item per configured button and hotkey, which is also what makes
    /// their keys work anywhere in the window.
    private func rebuildCommandsMenu() {
        commandsMenu.removeAllItems()
        let config = Config.current
        for (commands, header) in [(config.buttons, "Buttons"), (config.hotkeys, "Hotkeys")] where !commands.isEmpty {
            if commandsMenu.numberOfItems > 0 { commandsMenu.addItem(.separator()) }
            let title = NSMenuItem(title: header, action: nil, keyEquivalent: "")
            title.isEnabled = false
            commandsMenu.addItem(title)
            for command in commands {
                let item = NSMenuItem(title: command.label, action: #selector(MainWindowController.runMenuCommand(_:)),
                                      keyEquivalent: command.key?.equivalent ?? "")
                item.keyEquivalentModifierMask = command.key?.modifiers ?? []
                item.representedObject = CommandBox(command.command, command.run)
                item.toolTip = command.command
                commandsMenu.addItem(item)
            }
        }
        commandsMenu.addItem(.separator())
        commandsMenu.addItem(withTitle: "Edit Config…", action: #selector(editConfig(_:)), keyEquivalent: ",")
        commandsMenu.addItem(withTitle: "Reload Config", action: #selector(reloadConfig(_:)), keyEquivalent: "")
    }

    @objc func toggleHidden(_ sender: Any?) {
        Prefs.showHidden.toggle()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleHidden(_:)) {
            item.state = Prefs.showHidden ? .on : .off
        }
        return true
    }

    // MARK: - Menu

    private func buildMenu() -> NSMenu {
        let main = NSMenu()
        typealias L = ListerViewController
        typealias W = MainWindowController

        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let holder = NSMenuItem()
            holder.submenu = menu
            main.addItem(holder)
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "",
                  _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = mods
            return item
        }
        let sep = { NSMenuItem.separator() }
        let placesItem = { [self] (title: String, menu: NSMenu) -> NSMenuItem in
            menu.delegate = self
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = menu
            return item
        }

        submenu("Files", [
            item("About Files", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            sep(),
            // ⌘H is taken by "Show Hidden Files", as Ctrl+H is on Linux.
            item("Hide Files", #selector(NSApplication.hide(_:))),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            sep(),
            item("Quit Files", #selector(NSApplication.terminate(_:)), "q"),
        ])
        submenu("File", [
            item("New Window", #selector(newDualWindow(_:)), "n"),
            item("New Single-Lister Window", #selector(newSingleWindow(_:)), "n", [.command, .option]),
            sep(),
            item("Open", #selector(L.openSelection(_:)), "o"),
            item("Quick Look", #selector(L.toggleQuickLook(_:)), "y"),
            item("View", #selector(L.viewSelection(_:)), "y", [.command, .option]),
            item("Properties…", #selector(L.showProperties(_:)), "\r", .option),
            item("Open Terminal Here", #selector(W.openTerminal(_:))),
            sep(),
            item("New Folder", #selector(L.newFolder(_:)), "n", [.command, .shift]),
            item("Rename", #selector(L.rename(_:))),
            sep(),
            item("Move to Trash", #selector(L.trashSelection(_:))),
            item("Delete Permanently…", #selector(L.deleteSelection(_:))),
            sep(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
        ])
        submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            sep(),
            item("Cut", #selector(L.cut(_:)), "x"),
            item("Copy", #selector(L.copy(_:)), "c"),
            item("Paste", #selector(L.paste(_:)), "v"),
            item("Select All", #selector(NSResponder.selectAll(_:)), "a"),
            sep(),
            item("Copy Path", #selector(L.copyPath(_:)), "c", [.command, .option]),
        ])
        submenu("View", [
            item("Show Hidden Files", #selector(toggleHidden(_:)), "h"),
            item("Show Hidden Files", #selector(toggleHidden(_:)), ".", [.command, .shift]),
            sep(),
            item("Refresh", #selector(L.refresh(_:)), "r"),
            item("Edit Path", #selector(L.editPath(_:)), "l"),
            item("Filter", #selector(L.showFilter(_:)), "f"),
            item("Terminal Pane", #selector(W.toggleTerminal(_:)), "`", .control),
            sep(),
            item("Compare SOURCE and DEST", #selector(W.compareListers(_:))),
            item("Sync SOURCE to DEST…", #selector(W.openSync(_:))),
        ])
        let down = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
        submenu("Terminal", [
            item("Show Terminal Pane", #selector(W.toggleTerminal(_:)), "`", .control),
            item("New Tab", #selector(W.newTerminalTab(_:)), "t"),
            item("Close Tab", #selector(W.closeTerminalTab(_:)), "w", [.command, .shift]),
            item("Next Tab", #selector(W.nextTerminalTab(_:)), "]", [.command, .shift]),
            item("Previous Tab", #selector(W.previousTerminalTab(_:)), "[", [.command, .shift]),
            sep(),
            item("Ask Claude About Selection", #selector(W.askClaude(_:)), "a", [.command, .shift]),
            sep(),
            item("Previous Prompt", #selector(W.previousPrompt(_:)), String(Character(UnicodeScalar(NSUpArrowFunctionKey)!)), [.command, .option]),
            item("Next Prompt", #selector(W.nextPrompt(_:)), down, [.command, .option]),
            item("Copy Output of Last Command", #selector(W.copyLastOutput(_:)), "c", [.command, .option, .shift]),
            sep(),
            item("Claude Code Integration…", #selector(W.installClaudeIntegration(_:))),
        ])
        submenu("Go", [
            item("Back", #selector(L.goBack(_:)), "["),
            item("Forward", #selector(L.goForward(_:)), "]"),
            item("Enclosing Folder", #selector(L.goUp(_:)), String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))),
            sep(),
            item("Home", #selector(L.goHome(_:)), "h", [.command, .shift]),
            item("Root (/)", #selector(L.goRoot(_:)), "/", [.command, .shift]),
            item("Go to Folder…", #selector(L.editPath(_:)), "g", [.command, .shift]),
            sep(),
            placesItem("Volumes", volumesMenu),
            placesItem("Cloud Storage", cloudMenu),
            item("Connect to Server…", #selector(L.connectToServer(_:)), "k"),
            item("Eject", #selector(W.ejectVolume(_:)), "e"),
        ])
        let commandsHolder = NSMenuItem()
        commandsHolder.submenu = commandsMenu
        main.addItem(commandsHolder)
        layoutsMenu.delegate = self
        let layoutsHolder = NSMenuItem()
        layoutsHolder.submenu = layoutsMenu
        main.addItem(layoutsHolder)
        let window = NSMenu(title: "Window")
        window.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        window.addItem(item("Zoom", #selector(NSWindow.performZoom(_:))))
        let windowHolder = NSMenuItem()
        windowHolder.submenu = window
        main.addItem(windowHolder)
        NSApp.windowsMenu = window
        return main
    }
}
