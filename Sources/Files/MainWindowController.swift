import AppKit

/// A dual-lister window. Whichever lister you last touched is SOURCE and the
/// other is DEST; commands act on the SOURCE selection and target DEST.
final class MainWindowController: NSWindowController, NSWindowDelegate, NSSplitViewDelegate, ListerHost {
    private let left: ListerViewController
    private let right: ListerViewController
    private(set) var source: ListerViewController
    var dest: ListerViewController { source === left ? right : left }

    let terminalPane = TerminalPane()
    private let outerSplit = NSSplitView()
    private let bank = ButtonBank()
    private let jobBar = NSStackView()
    private let jobLabel = NSTextField(labelWithString: "")
    private let jobProgress = NSProgressIndicator()

    init() {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let downloads = home.appendingPathComponent("Downloads")
        left = ListerViewController(side: "left", directory: Self.initialDirectory("left", fallback: home))
        right = ListerViewController(side: "right", directory: Self.initialDirectory("right", fallback: downloads))
        source = left

        let window = MainWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.minSize = NSSize(width: 700, height: 400)
        super.init(window: window)
        window.delegate = self
        window.terminalView = terminalPane.terminal

        left.host = self
        right.host = self
        window.contentView = buildContent()
        window.setFrameAutosaveName("MainWindow")
        if !window.setFrameUsingName("MainWindow") { window.center() }
        updateRoles()
        window.initialFirstResponder = left.table

        FileOperations.shared.onStatus = { [weak self] status in self?.showJob(status) }
        bank.onRun = { [weak self] command, mode in self?.run(command, mode: mode) }
        terminalPane.onDirectoryChange = { [weak self] url in
            guard let self, TerminalPane.realPath(self.source.directory.path) != url.path else { return }
            self.source.navigate(to: url)
        }
        terminalPane.onExit = { [weak self] in self?.hideTerminal() }
        NotificationCenter.default.addObserver(forName: ConfigStore.changed, object: nil, queue: .main) { [weak self] _ in
            self?.bank.rebuild()
        }
        bank.rebuild()
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func initialDirectory(_ side: String, fallback: URL) -> URL {
        var isDirectory: ObjCBool = false
        if let path = Prefs.lastPath(side), FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return URL(fileURLWithPath: path)
        }
        return FileManager.default.fileExists(atPath: fallback.path) ? fallback : URL(fileURLWithPath: NSHomeDirectory())
    }

    private func buildContent() -> NSView {
        let listers = NSSplitView()
        listers.isVertical = true
        listers.dividerStyle = .thin
        listers.addArrangedSubview(left.view)
        listers.addArrangedSubview(right.view)
        listers.autosaveName = "ListerSplit"

        outerSplit.isVertical = false
        outerSplit.dividerStyle = .thin
        outerSplit.delegate = self
        outerSplit.addArrangedSubview(listers)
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

    // MARK: - SOURCE / DEST

    func listerDidBecomeActive(_ lister: ListerViewController) {
        guard lister !== source else { return }
        source = lister
        updateRoles()
        if !terminalPane.isHidden { terminalPane.follow(source.directory) }
    }

    func listerDidNavigate(_ lister: ListerViewController) {
        guard lister === source else { return }
        window?.title = lister.directory.path
        if !terminalPane.isHidden { terminalPane.follow(lister.directory) }
    }

    func otherLister(of lister: ListerViewController) -> ListerViewController {
        lister === left ? right : left
    }

    func switchLister(from lister: ListerViewController) {
        otherLister(of: lister).focusTable()
    }

    private func updateRoles() {
        source.role = .source
        dest.role = .dest
        window?.title = source.directory.path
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
            terminalPane.isHidden = false
            let height = outerSplit.bounds.height
            outerSplit.setPosition(height - min(260, height * 0.4), ofDividerAt: 0)
        }
        if terminalPane.isRunning {
            terminalPane.follow(source.directory)
        } else {
            terminalPane.start(in: source.directory)
        }
        if focus { window?.makeFirstResponder(terminalPane.terminal) }
    }

    func hideTerminal() {
        terminalPane.isHidden = true
        outerSplit.adjustSubviews()
        source.focusTable()
    }

    // MARK: - Commands

    @objc func runMenuCommand(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? CommandBox else { return }
        run(box.command, mode: box.run)
    }

    @objc func copyToDest(_ sender: Any?) {
        let urls = source.selectedURLs
        guard !urls.isEmpty else { return NSSound.beep() }
        FileOperations.shared.enqueue(.copy, urls, to: dest.directory)
    }

    @objc func moveToDest(_ sender: Any?) {
        let urls = source.selectedURLs
        guard !urls.isEmpty else { return NSSound.beep() }
        FileOperations.shared.enqueue(.move, urls, to: dest.directory)
    }

    @objc func swapListers(_ sender: Any?) {
        let (a, b) = (left.directory, right.directory)
        left.navigate(to: b)
        right.navigate(to: a)
    }

    @objc func sameDirectoryInDest(_ sender: Any?) {
        dest.navigate(to: source.directory)
    }

    @objc func openTerminal(_ sender: Any?) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", Config.current.terminalApp, source.directory.path]
        do {
            try process.run()
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    // Menu commands sent while focus is outside a lister go to SOURCE.
    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
        source.responds(to: action) ? source : super.supplementalTarget(forAction: action, sender: sender)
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
