import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var windowController: MainWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Prefs.register()
        ConfigStore.start()
        NSApp.mainMenu = buildMenu()
        NotificationCenter.default.addObserver(forName: ConfigStore.changed, object: nil, queue: .main) { [weak self] _ in
            self?.rebuildCommandsMenu()
        }
        rebuildCommandsMenu()
        showMainWindow()
        NSApp.activate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    private func showMainWindow() {
        if windowController == nil { windowController = MainWindowController() }
        windowController?.showWindow(nil)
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
            item("Open", #selector(L.openSelection(_:)), "o"),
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
            item("Terminal Pane", #selector(W.toggleTerminal(_:)), "`", .control),
        ])
        submenu("Go", [
            item("Back", #selector(L.goBack(_:)), "["),
            item("Forward", #selector(L.goForward(_:)), "]"),
            item("Enclosing Folder", #selector(L.goUp(_:)), String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))),
            sep(),
            item("Home", #selector(L.goHome(_:)), "h", [.command, .shift]),
            item("Root (/)", #selector(L.goRoot(_:)), "/", [.command, .shift]),
            item("Go to Folder…", #selector(L.editPath(_:)), "g", [.command, .shift]),
        ])
        let commandsHolder = NSMenuItem()
        commandsHolder.submenu = commandsMenu
        main.addItem(commandsHolder)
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
