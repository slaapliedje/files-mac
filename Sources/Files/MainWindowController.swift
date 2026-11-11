import AppKit

/// A dual-lister window. Whichever lister you last touched is SOURCE and the
/// other is DEST; F5/F6 copy and move the SOURCE selection into DEST.
final class MainWindowController: NSWindowController, NSWindowDelegate, ListerHost {
    private let left: ListerViewController
    private let right: ListerViewController
    private var source: ListerViewController
    private var dest: ListerViewController { source === left ? right : left }

    private let jobBar = NSStackView()
    private let jobLabel = NSTextField(labelWithString: "")
    private let jobProgress = NSProgressIndicator()

    init() {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let downloads = home.appendingPathComponent("Downloads")
        left = ListerViewController(side: "left", directory: Self.initialDirectory("left", fallback: home))
        right = ListerViewController(side: "right", directory: Self.initialDirectory("right", fallback: downloads))
        source = left

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.minSize = NSSize(width: 700, height: 400)
        super.init(window: window)
        window.delegate = self
        window.setFrameAutosaveName("MainWindow")
        if !window.setFrameUsingName("MainWindow") { window.center() }

        left.host = self
        right.host = self
        window.contentView = buildContent()
        updateRoles()
        window.initialFirstResponder = left.table

        FileOperations.shared.onStatus = { [weak self] status in self?.showJob(status) }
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
        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(left.view)
        split.addArrangedSubview(right.view)
        split.autosaveName = "ListerSplit"

        let buttons: [(String, Selector)] = [
            ("F2 Rename", #selector(ListerViewController.rename(_:))),
            ("F4 Terminal", #selector(openTerminal(_:))),
            ("F5 Copy", #selector(copyToDest(_:))),
            ("F6 Move", #selector(moveToDest(_:))),
            ("F7 MkDir", #selector(ListerViewController.newFolder(_:))),
            ("F8 Delete", #selector(ListerViewController.trashSelection(_:))),
            ("⇄ Swap", #selector(swapListers(_:))),
            ("= Same Dir", #selector(sameDirectoryInDest(_:))),
        ]
        let bank = NSStackView(views: buttons.map { title, action in
            let button = NSButton(title: title, target: nil, action: action)
            button.bezelStyle = .push
            button.controlSize = .small
            button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            return button
        })
        bank.distribution = .fillEqually
        bank.spacing = 4
        bank.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)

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

        let stack = NSStackView(views: [split, bank, jobBar])
        stack.orientation = .vertical
        stack.spacing = 0
        for view in [split, bank, jobBar] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        split.setContentHuggingPriority(.defaultLow, for: .vertical)
        return stack
    }

    // MARK: - SOURCE / DEST

    func listerDidBecomeActive(_ lister: ListerViewController) {
        guard lister !== source else { return }
        source = lister
        updateRoles()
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

    // MARK: - Commands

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
        process.arguments = ["-a", Prefs.terminalApp, source.directory.path]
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
