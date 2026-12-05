import AppKit

/// A window with one or two listers, a button bank and an optional terminal.
/// SOURCE and DEST are global across windows (see ListerRegistry); commands act
/// on the SOURCE selection and target DEST, wherever they are.
final class MainWindowController: NSWindowController, NSWindowDelegate, NSSplitViewDelegate, ListerHost {
    static let willClose = Notification.Name("org.mmga.files.windowWillClose")

    let listers: [ListerViewController]
    /// The lister in this window that was active most recently.
    private var activeLister: ListerViewController

    var source: ListerViewController { ListerRegistry.shared.source ?? activeLister }
    var dest: ListerViewController? {
        let dest = ListerRegistry.shared.dest
        return dest === source ? nil : dest
    }

    let terminalPane = TerminalPane()
    private let outerSplit = NSSplitView()
    private let bank = ButtonBank()
    private let jobBar = NSStackView()
    private let jobLabel = NSTextField(labelWithString: "")
    private let jobProgress = NSProgressIndicator()

    init(layout: WindowLayout) {
        let paths = layout.paths.isEmpty ? [NSHomeDirectory()] : Array(layout.paths.prefix(2))
        let names = paths.count == 1 ? ["single"] : ["left", "right"]
        listers = zip(paths, names).map { path, name in
            ListerViewController(directory: Self.existingDirectory(path), autosaveName: name)
        }
        activeLister = listers[0]

        let window = MainWindow(contentRect: NSRect(x: 0, y: 0, width: paths.count == 1 ? 700 : 1200, height: 760),
                                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                backing: .buffered, defer: false)
        window.minSize = NSSize(width: paths.count == 1 ? 420 : 700, height: 400)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.terminalView = terminalPane.terminal

        listers.forEach { $0.host = self }
        window.contentView = buildContent()
        listers.forEach(ListerRegistry.shared.add)
        if let frame = layout.frame {
            window.setFrame(NSRectFromString(frame), display: false)
        } else {
            window.center()
        }
        window.title = Remote.display(activeLister.directory)
        window.initialFirstResponder = activeLister.table

        FileOperations.shared.addStatusObserver { [weak self] status in self?.showJob(status) }
        bank.onRun = { [weak self] command, mode in self?.run(command, mode: mode) }
        terminalPane.onDirectoryChange = { [weak self] url in
            guard let self, self.activeLister.remote == nil,
                  TerminalPane.realPath(self.activeLister.directory.path) != url.path else { return }
            self.activeLister.navigate(to: url)
        }
        terminalPane.onExit = { [weak self] in self?.hideTerminal() }
        NotificationCenter.default.addObserver(forName: ConfigStore.changed, object: nil, queue: .main) { [weak self] _ in
            self?.bank.rebuild()
        }
        bank.rebuild()
        if layout.terminal {
            DispatchQueue.main.async { self.showTerminal(focus: false) }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    var layout: WindowLayout {
        WindowLayout(frame: window.map { NSStringFromRect($0.frame) },
                     paths: listers.map { Remote.storable($0.directory) },
                     terminal: !terminalPane.isHidden)
    }

    private static func existingDirectory(_ path: String) -> URL {
        if path.hasPrefix("sftp://"), let url = URL(string: path), Remote.split(url) != nil { return url }
        var url = URL(fileURLWithPath: path)
        if let (archive, inner) = ArchiveSupport.split(url), (try? ArchiveIndex.load(archive))?.isDirectory(inner) == true {
            return url
        }
        var isDirectory: ObjCBool = false
        while !(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue) {
            guard url.path != "/" else { return URL(fileURLWithPath: NSHomeDirectory()) }
            url.deleteLastPathComponent()
        }
        return url
    }

    private func buildContent() -> NSView {
        let listerSplit = NSSplitView()
        listerSplit.isVertical = true
        listerSplit.dividerStyle = .thin
        listers.forEach { listerSplit.addArrangedSubview($0.view) }

        outerSplit.isVertical = false
        outerSplit.dividerStyle = .thin
        outerSplit.delegate = self
        outerSplit.addArrangedSubview(listerSplit)
        outerSplit.addArrangedSubview(terminalPane)
        outerSplit.setHoldingPriority(.defaultLow - 1, forSubviewAt: 0)
        outerSplit.setHoldingPriority(.defaultLow + 1, forSubviewAt: 1)
        terminalPane.isHidden = true

        jobProgress.style = .bar
        jobProgress.controlSize = .small
        jobProgress.minValue = 0
        jobProgress.maxValue = 1
        jobLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        jobLabel.lineBreakMode = .byTruncatingMiddle
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelJob))
        cancel.controlSize = .small
        jobBar.setViews([jobLabel, jobProgress, cancel], in: .leading)
        jobBar.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        jobBar.isHidden = true
        jobProgress.widthAnchor.constraint(equalToConstant: 240).isActive = true

        let stack = NSStackView(views: [outerSplit, bank, jobBar])
        stack.orientation = .vertical
        stack.spacing = 0
        for view in [outerSplit, bank, jobBar] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        outerSplit.setContentHuggingPriority(.defaultLow, for: .vertical)
        bank.setContentHuggingPriority(.required, for: .vertical)
        return stack
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        max(proposed, 150)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        min(proposed, splitView.bounds.height - 80)
    }

    func windowWillClose(_ notification: Notification) {
        listers.forEach(ListerRegistry.shared.remove)
        terminalPane.terminate()
        NotificationCenter.default.post(name: Self.willClose, object: self)
    }

    // MARK: - ListerHost

    func listerDidBecomeActive(_ lister: ListerViewController) {
        ListerRegistry.shared.activate(lister)
        guard lister !== activeLister else { return }
        activeLister = lister
        window?.title = Remote.display(lister.directory)
        if !terminalPane.isHidden, lister.remote == nil { terminalPane.follow(lister.realDirectory) }
    }

    func listerDidNavigate(_ lister: ListerViewController) {
        guard lister === activeLister else { return }
        window?.title = Remote.display(lister.directory)
        if !terminalPane.isHidden, lister.remote == nil { terminalPane.follow(lister.realDirectory) }
    }

    func otherLister(of lister: ListerViewController) -> ListerViewController? {
        ListerRegistry.shared.counterpart(of: lister)
    }

    /// Tab: the other lister in this window, or DEST/SOURCE in another window.
    func switchLister(from lister: ListerViewController) {
        let target = listers.first { $0 !== lister } ?? ListerRegistry.shared.counterpart(of: lister)
        guard let target else { return NSSound.beep() }
        target.view.window?.makeKeyAndOrderFront(nil)
        target.focusTable()
    }

    func runCommand(_ command: String, mode: Config.RunMode, selection: [URL], target: URL?) {
        run(command, mode: mode, selection: selection, target: target)
    }

    // MARK: - Terminal pane

    @objc func toggleTerminal(_ sender: Any?) {
        if terminalPane.isHidden {
            showTerminal(focus: true)
        } else if window?.firstResponder === terminalPane.terminal {
            hideTerminal()
        } else {
            window?.makeFirstResponder(terminalPane.terminal)
        }
    }

    func showTerminal(focus: Bool) {
        if terminalPane.isHidden {
            NotificationCenter.default.post(name: Session.changed, object: nil)
            terminalPane.isHidden = false
            // setPosition right after unhiding can leave both panes 0 high (a blank
            // window), so give the two subviews their heights directly.
            outerSplit.layoutSubtreeIfNeeded()
            let total = outerSplit.bounds.height - outerSplit.dividerThickness
            let terminalHeight = max(80, min(260, total * 0.4))
            let width = outerSplit.bounds.width
            outerSplit.arrangedSubviews[0].frame = NSRect(x: 0, y: 0, width: width, height: total - terminalHeight)
            terminalPane.frame = NSRect(x: 0, y: total - terminalHeight + outerSplit.dividerThickness,
                                        width: width, height: terminalHeight)
            outerSplit.adjustSubviews()
        }
        if terminalPane.isRunning {
            if activeLister.remote == nil { terminalPane.follow(activeLister.realDirectory) }
        } else {
            terminalPane.start(in: activeLister.realDirectory)
        }
        if focus { window?.makeFirstResponder(terminalPane.terminal) }
    }

    func hideTerminal() {
        NotificationCenter.default.post(name: Session.changed, object: nil)
        terminalPane.isHidden = true
        outerSplit.adjustSubviews()
        activeLister.focusTable()
    }

    // MARK: - Commands

    @objc func runMenuCommand(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? CommandBox else { return }
        run(box.command, mode: box.run)
    }

    @objc func copyToDest(_ sender: Any?) {
        transfer(.copy)
    }

    @objc func moveToDest(_ sender: Any?) {
        transfer(.move)
    }

    private func transfer(_ kind: FileOperations.Kind) {
        let urls = source.selectedURLs
        guard !urls.isEmpty, let dest else { return NSSound.beep() }
        if dest.archiveLocation != nil {
            return readOnlyAlert("Can't copy into an archive", "Archives are browsed read-only.")
        }
        if source.archiveLocation != nil {
            if dest.remote != nil {
                return readOnlyAlert("Can't copy from an archive to a server", "Extract to a local folder first.")
            }
            guard kind == .copy else {
                return readOnlyAlert("Can't move out of an archive", "Archives are read-only. Use Copy (F5) to extract.")
            }
            return FileOperations.shared.enqueue(.extract, urls, to: dest.directory)
        }
        FileOperations.shared.enqueue(kind, urls, to: dest.directory)
    }

    func readOnlyAlert(_ message: String, _ detail: String) {
        NSSound.beep()
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        alert.beginSheetModal(for: window!)
    }

    @objc func ejectVolume(_ sender: Any?) {
        guard let volume = Volumes.ejectableVolume(containing: source.directory) else {
            NSSound.beep()
            return readOnlyAlert("Nothing to eject", "SOURCE isn't on a removable disk or network share.")
        }
        Volumes.eject(volume) { [weak self] error in
            if let error, let window = self?.window { NSAlert(error: error).beginSheetModal(for: window) }
        }
    }

    @objc func swapListers(_ sender: Any?) {
        guard let dest else { return NSSound.beep() }
        let (a, b) = (source.directory, dest.directory)
        source.navigate(to: b)
        dest.navigate(to: a)
    }

    @objc func sameDirectoryInDest(_ sender: Any?) {
        guard let dest else { return NSSound.beep() }
        dest.navigate(to: source.directory)
    }

    @objc func openTerminal(_ sender: Any?) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        if let (host, path) = source.remote {
            return runSSHTerminal(host, path)
        }
        process.arguments = ["-a", Config.current.terminalApp, source.directory.path]
        do {
            try process.run()
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    // Menu commands sent while focus is outside a lister go to this window's lister.
    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
        activeLister.responds(to: action) ? activeLister : super.supplementalTarget(forAction: action, sender: sender)
    }

    // MARK: - Job status

    private func showJob(_ status: FileOperations.Status?) {
        guard let status else {
            jobBar.isHidden = true
            return
        }
        jobBar.isHidden = false
        jobLabel.stringValue = status.queued > 0 ? "\(status.title) — \(status.queued) more queued" : status.title
        if let fraction = status.fraction {
            jobProgress.isIndeterminate = false
            jobProgress.doubleValue = fraction
        } else {
            jobProgress.isIndeterminate = true
            jobProgress.startAnimation(nil)
        }
    }

    @objc private func cancelJob() {
        FileOperations.shared.cancel()
    }
}

/// Lets keys without ⌘ (F-keys, ⌃-combos) reach programs in the embedded
/// terminal, such as mc or htop, instead of firing menu shortcuts. The one
/// exception is the key that toggles the pane.
final class MainWindow: NSWindow {
    weak var terminalView: NSView?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let terminalView, firstResponder === terminalView,
              !event.modifierFlags.contains(.command), !togglesTerminal(event) else {
            return super.performKeyEquivalent(with: event)
        }
        terminalView.keyDown(with: event)
        return true
    }

    private func togglesTerminal(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
        if event.charactersIgnoringModifiers == "`" && flags == .control { return true }
        return (Config.current.buttons + Config.current.hotkeys).contains { command in
            guard MainWindowController.isBuiltin(command.command, named: "terminalpane"),
                  let key = command.key else { return false }
            return event.charactersIgnoringModifiers == key.equivalent && flags == key.modifiers
        }
    }
}

/// The Opus-style button bank: a grid of config-defined buttons. Left-click
/// runs `command`, right-click runs `right`.
final class ButtonBank: NSView {
    var onRun: ((String, Config.RunMode) -> Void)?
    private let grid = NSStackView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        grid.orientation = .vertical
        grid.spacing = 3
        grid.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        grid.translatesAutoresizingMaskIntoConstraints = false
        addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: trailingAnchor),
            grid.topAnchor.constraint(equalTo: topAnchor),
            grid.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func rebuild() {
        grid.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let config = Config.current
        let buttons = config.buttons.map(makeButton)
        stride(from: 0, to: buttons.count, by: config.bankColumns).forEach { start in
            var row: [NSView] = Array(buttons[start..<min(start + config.bankColumns, buttons.count)])
            // Pad the last row so every button keeps the same width.
            while row.count < config.bankColumns { row.append(NSView()) }
            let stack = NSStackView(views: row)
            stack.distribution = .fillEqually
            stack.spacing = 4
            grid.addArrangedSubview(stack)
            stack.widthAnchor.constraint(equalTo: grid.widthAnchor, constant: -12).isActive = true
        }
        isHidden = buttons.isEmpty
    }

    private func makeButton(_ command: Config.Command) -> NSButton {
        let button = BankButton(command: command, target: self, action: #selector(clicked(_:)))
        let title = NSMutableAttributedString()
        if let key = command.key {
            title.append(NSAttributedString(string: key.display + " ", attributes: [
                .foregroundColor: NSColor.secondaryLabelColor,
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize - 1),
            ]))
        }
        title.append(NSAttributedString(string: command.label, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
        ]))
        button.attributedTitle = title
        button.bezelStyle = .push
        button.controlSize = .small
        button.lineBreakMode = .byTruncatingTail
        var tip = command.command
        if let right = command.rightCommand { tip += "\nRight-click: \(right)" }
        button.toolTip = tip
        return button
    }

    @objc private func clicked(_ sender: BankButton) {
        onRun?(sender.command.command, sender.command.run)
    }

    fileprivate func rightClicked(_ sender: BankButton) {
        guard let right = sender.command.rightCommand else { return NSSound.beep() }
        onRun?(right, sender.command.run)
    }
}

private final class BankButton: NSButton {
    let command: Config.Command

    init(command: Config.Command, target: AnyObject, action: Selector) {
        self.command = command
        super.init(frame: .zero)
        self.target = target
        self.action = action
        setButtonType(.momentaryPushIn)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func rightMouseDown(with event: NSEvent) {
        highlight(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.highlight(false) }
        (target as? ButtonBank)?.rightClicked(self)
    }
}
