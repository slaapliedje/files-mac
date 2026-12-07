import AppKit

extension MainWindowController {
    /// Colours both listers by how their items compare, and selects what's new
    /// or newer on each side so F5 copies the difference across.
    @objc func compareListers(_ sender: Any?) {
        if let (left, right) = filesToCompare() {
            guard left.isFileURL, right.isFileURL else {
                return readOnlyAlert("Comparing files works on local files", "Copy the files here first (F5).")
            }
            return FileCompareWindowController.compare(left, right)
        }
        guard let dest else { return NSSound.beep() }
        let source = self.source
        let (left, right) = (source.allItems, dest.allItems)
        let (leftDir, rightDir) = (source.directory, dest.directory)
        let deep = source.archiveLocation == nil && dest.archiveLocation == nil
            && source.remote == nil && dest.remote == nil
        let includeHidden = Prefs.showHidden
        DispatchQueue.global(qos: .userInitiated).async { [weak source, weak dest] in
            let marks = FolderCompare.compareListings(left, right, deep: deep, includeHidden: includeHidden)
            DispatchQueue.main.async {
                guard let source, let dest, source.directory == leftDir, dest.directory == rightDir else { return }
                func picks(_ marks: [String: FolderCompare.State]) -> Set<String> {
                    Set(marks.filter { $0.value == .onlyHere || $0.value == .newer }.keys)
                }
                source.showComparison(marks.left, selecting: picks(marks.left))
                dest.showComparison(marks.right, selecting: picks(marks.right))
            }
        }
    }

    /// Two files selected in SOURCE, or one in SOURCE and one in DEST: Compare
    /// opens them side by side instead of comparing the folders.
    private func filesToCompare() -> (URL, URL)? {
        func files(_ lister: ListerViewController?) -> [URL]? {
            guard let lister, lister.archiveLocation == nil else { return nil }
            let selected = lister.selectedItems
            guard selected.allSatisfy({ !$0.isDirectory }) else { return nil }
            return selected.map(\.url)
        }
        guard let here = files(source) else { return nil }
        if here.count == 2 { return (here[0], here[1]) }
        if here.count == 1, let there = files(dest), there.count == 1 { return (here[0], there[0]) }
        return nil
    }

    @objc func openSync(_ sender: Any?) {
        guard let dest else { return NSSound.beep() }
        guard source.archiveLocation == nil, dest.archiveLocation == nil else {
            return readOnlyAlert("Can't sync an archive", "Archives are browsed read-only. Extract it first (F5).")
        }
        guard source.remote == nil, dest.remote == nil else {
            return readOnlyAlert("Sync works on local folders for now", "Use Compare (F9) and F5 to copy differences to or from a server.")
        }
        SyncWindowController.open(left: source.directory, right: dest.directory)
    }
}

/// Previews a recursive sync between two folders, lets you change what
/// happens to each item, then hands the result to `FileOperations`.
final class SyncWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource,
                                  NSTableViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
    private static var open: Set<SyncWindowController> = []

    private var left: URL
    private var right: URL
    private var options = SyncPlan.Options()
    private var items: [SyncPlan.Item] = []
    private var generation = 0
    private var finishObserver: NSObjectProtocol?

    private let leftLabel = NSTextField(labelWithString: "")
    private let rightLabel = NSTextField(labelWithString: "")
    private let modePopup = NSPopUpButton()
    private let contentsCheck = NSButton(checkboxWithTitle: "Compare contents", target: nil, action: nil)
    private let hiddenCheck = NSButton(checkboxWithTitle: "Hidden files", target: nil, action: nil)
    private let excludeField = NSTextField()
    private let table = SyncTableView()
    private let spinner = NSProgressIndicator()
    private let summaryLabel = NSTextField(labelWithString: "")
    private let syncButton = NSButton(title: "Sync", target: nil, action: nil)

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    static func open(left: URL, right: URL) {
        let controller = SyncWindowController(left: left, right: right)
        open.insert(controller)
        controller.showWindow(nil)
        controller.rescan()
    }

    private init(left: URL, right: URL) {
        self.left = left
        self.right = right
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 520),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "Sync"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 640, height: 300)
        super.init(window: window)
        window.delegate = self
        buildUI()
        window.center()
        finishObserver = NotificationCenter.default.addObserver(
            forName: FileOperations.didFinish, object: nil, queue: .main) { [weak self] _ in self?.rescan() }
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Layout

    private func buildUI() {
        guard let content = window?.contentView else { return }

        for label in [leftLabel, rightLabel] {
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let swap = NSButton(image: NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: "Swap")!,
                            target: self, action: #selector(swapSides))
        swap.bezelStyle = .accessoryBarAction
        swap.toolTip = "Swap SOURCE and DEST"
        let paths = NSStackView(views: [leftLabel, swap, rightLabel])
        paths.distribution = .fill
        leftLabel.widthAnchor.constraint(equalTo: rightLabel.widthAnchor).isActive = true

        for mode in SyncPlan.Mode.allCases { modePopup.addItem(withTitle: mode.title) }
        modePopup.target = self
        modePopup.action = #selector(optionsChanged)
        modePopup.toolTip = """
            Update: copy new and newer files to DEST, never delete.
            Mirror: make DEST identical to SOURCE; extra items in DEST go to the Trash.
            Two-way: copy new files both ways; the newer copy wins.
            """
        for check in [contentsCheck, hiddenCheck] {
            check.target = self
            check.action = #selector(optionsChanged)
        }
        contentsCheck.toolTip = "Read files with equal sizes to compare their bytes (slow on big folders)"
        hiddenCheck.state = options.includeHidden ? .on : .off
        excludeField.stringValue = options.excludes.joined(separator: "; ")
        excludeField.placeholderString = "Exclude (glob; glob)"
        excludeField.delegate = self
        excludeField.target = self
        excludeField.action = #selector(optionsChanged)
        excludeField.toolTip = "Names to leave out, matched in every folder, e.g. .DS_Store; node_modules; *.o"
        let excludeLabel = NSTextField(labelWithString: "Exclude:")
        let controls = NSStackView(views: [modePopup, contentsCheck, hiddenCheck, excludeLabel, excludeField])
        excludeField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let columns: [(String, String, CGFloat)] = [
            ("action", "", 34), ("path", "Path", 330), ("left", "SOURCE", 150),
            ("right", "DEST", 150), ("reason", "Why", 140),
        ]
        for (id, title, width) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = id == "action" ? 34 : 60
            if id == "action" { column.maxWidth = 34 }
            table.addTableColumn(column)
        }
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = true
        table.usesAlternatingRowBackgroundColors = true
        table.style = .fullWidth
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.onKey = { [weak self] in self?.handleKey($0) ?? false }
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let help = NSTextField(labelWithString: "→ ← ⌫ Space change the selected rows")
        help.textColor = .secondaryLabelColor
        help.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        syncButton.target = self
        syncButton.action = #selector(runSync)
        syncButton.keyEquivalent = "\r"
        syncButton.keyEquivalentModifierMask = .command
        syncButton.toolTip = "⌘Return"
        let close = NSButton(title: "Close", target: self, action: #selector(closeWindow))
        close.keyEquivalent = "\u{1b}"
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        summaryLabel.lineBreakMode = .byTruncatingTail
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let bottom = NSStackView(views: [spinner, summaryLabel, spacer, help, close, syncButton])

        let stack = NSStackView(views: [paths, controls, scroll, bottom])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
        for view in [paths, controls, scroll, bottom] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        }
        scroll.setContentHuggingPriority(.init(1), for: .vertical)
        updatePaths()
    }

    private func updatePaths() {
        leftLabel.stringValue = "SOURCE  " + (left.path as NSString).abbreviatingWithTildeInPath
        rightLabel.stringValue = "DEST  " + (right.path as NSString).abbreviatingWithTildeInPath
        leftLabel.toolTip = left.path
        rightLabel.toolTip = right.path
    }

    // MARK: - Scanning

    @objc private func optionsChanged() {
        options.mode = SyncPlan.Mode(rawValue: modePopup.indexOfSelectedItem) ?? .update
        options.contents = contentsCheck.state == .on
        options.includeHidden = hiddenCheck.state == .on
        options.excludes = excludeField.stringValue
            .split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        rescan()
    }

    @objc private func swapSides() {
        (left, right) = (right, left)
        updatePaths()
        rescan()
    }

    private func rescan() {
        generation += 1
        let generation = generation
        let flag = CancelFlag()
        cancelFlagBox = flag
        let (left, right, options) = (left, right, options)
        items = []
        table.reloadData()
        spinner.startAnimation(nil)
        syncButton.isEnabled = false
        summaryLabel.stringValue = "Comparing…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var lastReport = Date.distantPast
            let result = Result {
                try SyncPlan.build(left: left, right: right, options: options,
                                   isCancelled: { flag.isCancelled }) { folder in
                    guard Date().timeIntervalSince(lastReport) > 0.1 else { return }
                    lastReport = Date()
                    DispatchQueue.main.async {
                        guard let self, generation == self.generation else { return }
                        self.summaryLabel.stringValue = "Comparing \(folder.isEmpty ? "…" : folder)"
                    }
                }
            }
            DispatchQueue.main.async {
                guard let self, generation == self.generation else { return }
                self.spinner.stopAnimation(nil)
                switch result {
                case .success(let items):
                    self.items = items
                    self.table.reloadData()
                    self.updateSummary()
                case .failure(let error as CocoaError) where error.code == .userCancelled:
                    break
                case .failure(let error):
                    self.summaryLabel.stringValue = "⚠︎ \(error.localizedDescription)"
                }
            }
        }
    }

    /// The flag for the scan in progress; replacing it cancels the old scan.
    private var cancelFlagBox: CancelFlag? {
        didSet { oldValue?.cancel() }
    }

    private func updateSummary() {
        guard !items.isEmpty else {
            summaryLabel.stringValue = "✓ Folders are in sync"
            syncButton.isEnabled = false
            return
        }
        var right = 0, left = 0, trash = 0, skipped = 0, conflicts = 0
        var bytes: Int64 = 0
        for item in items {
            switch item.action {
            case .copyRight: right += 1; bytes += item.left?.isDirectory == false ? item.left!.size : 0
            case .copyLeft: left += 1; bytes += item.right?.isDirectory == false ? item.right!.size : 0
            case .trashRight: trash += 1
            case .skip: skipped += 1
            }
            if item.conflict && item.action == .skip { conflicts += 1 }
        }
        var parts: [String] = []
        if right > 0 { parts.append("→ \(right) to DEST") }
        if left > 0 { parts.append("← \(left) to SOURCE") }
        if trash > 0 { parts.append("✕ \(trash) to Trash") }
        if right + left > 0 { parts.append(Self.byteFormatter.string(fromByteCount: bytes)) }
        if skipped > 0 { parts.append("\(skipped) skipped") }
        if conflicts > 0 { parts.append("\(conflicts) need a decision") }
        summaryLabel.stringValue = parts.joined(separator: " · ")
        syncButton.isEnabled = right + left + trash > 0
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column, items.indices.contains(row) else { return nil }
        let item = items[row]
        let id = column.identifier
        let field = tableView.makeView(withIdentifier: id, owner: self) as? NSTextField ?? {
            let field = NSTextField(labelWithString: "")
            field.identifier = id
            field.lineBreakMode = .byTruncatingMiddle
            if id.rawValue == "action" { field.alignment = .center }
            return field
        }()
        field.textColor = .labelColor
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        switch id.rawValue {
        case "action":
            let (symbol, color) = Self.look(item.action)
            field.stringValue = symbol
            field.textColor = color
            field.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        case "path":
            let isDirectory = (item.left ?? item.right)?.isDirectory == true
            field.stringValue = item.path + (isDirectory ? "/" : "")
            if item.action == .skip { field.textColor = .secondaryLabelColor }
        case "left": field.stringValue = describe(item.left); field.textColor = .secondaryLabelColor
        case "right": field.stringValue = describe(item.right); field.textColor = .secondaryLabelColor
        default:
            field.stringValue = item.reason
            field.textColor = item.conflict ? .systemRed : .secondaryLabelColor
        }
        return field
    }

    private static func look(_ action: SyncPlan.Action) -> (String, NSColor) {
        switch action {
        case .copyRight: return ("→", .systemBlue)
        case .copyLeft: return ("←", .systemGreen)
        case .trashRight: return ("✕", .systemRed)
        case .skip: return ("–", .tertiaryLabelColor)
        }
    }

    private func describe(_ entry: FolderCompare.Entry?) -> String {
        guard let entry else { return "" }
        let date = Self.dateFormatter.string(from: entry.modified)
        return entry.isDirectory ? "folder · \(date)" : "\(Self.byteFormatter.string(fromByteCount: entry.size)) · \(date)"
    }

    // MARK: - Changing actions

    private func allowed(_ action: SyncPlan.Action, for item: SyncPlan.Item) -> Bool {
        switch action {
        case .copyRight: return item.left != nil
        case .copyLeft: return item.right != nil
        case .trashRight: return item.right != nil
        case .skip: return true
        }
    }

    private var targetRows: IndexSet {
        let clicked = table.clickedRow
        if clicked >= 0 && !table.selectedRowIndexes.contains(clicked) { return IndexSet(integer: clicked) }
        return table.selectedRowIndexes
    }

    private func set(_ action: SyncPlan.Action?, rows: IndexSet) {
        for row in rows where items.indices.contains(row) {
            let wanted = action ?? items[row].suggested
            if allowed(wanted, for: items[row]) { items[row].action = wanted } else { NSSound.beep() }
        }
        table.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
        updateSummary()
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard flags.isEmpty else { return false }
        switch Int(event.keyCode) {
        case 124: set(.copyRight, rows: table.selectedRowIndexes)   // →
        case 123: set(.copyLeft, rows: table.selectedRowIndexes)    // ←
        case 51, 117: set(.trashRight, rows: table.selectedRowIndexes) // ⌫ ⌦
        case 49: set(.skip, rows: table.selectedRowIndexes)         // Space
        default: return false
        }
        return true
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let rows = targetRows
        guard !rows.isEmpty else { return }
        let entries: [(String, SyncPlan.Action?)] = [
            ("Copy to DEST  →", .copyRight), ("Copy to SOURCE  ←", .copyLeft),
            ("Move DEST Copy to Trash  ✕", .trashRight), ("Skip", .skip), ("Suggested Action", nil),
        ]
        for (index, (title, action)) in entries.enumerated() {
            if action == nil { menu.addItem(.separator()) }
            let item = menu.addItem(withTitle: title, action: #selector(menuAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.isEnabled = action.map { action in rows.contains { allowed(action, for: items[$0]) } } ?? true
        }
        menu.autoenablesItems = false
    }

    @objc private func menuAction(_ sender: NSMenuItem) {
        let actions: [SyncPlan.Action?] = [.copyRight, .copyLeft, .trashRight, .skip, nil]
        set(actions[sender.tag], rows: targetRows)
    }

    // MARK: - Running

    @objc private func runSync() {
        let chosen = items.filter { $0.action != .skip }
        guard !chosen.isEmpty else { return }
        let trash = chosen.filter { $0.action == .trashRight }.count
        // Overwriting the newer copy, or anything a folder/file clash would replace.
        let risky = chosen.filter { item in
            guard let l = item.left, let r = item.right else { return false }
            if l.isDirectory != r.isDirectory { return true }
            return item.action == .copyRight ? r.modified > l.modified.addingTimeInterval(FolderCompare.tolerance)
                : item.action == .copyLeft ? l.modified > r.modified.addingTimeInterval(FolderCompare.tolerance)
                : false
        }.count
        if trash > 0 || risky > 0 {
            let alert = NSAlert()
            alert.messageText = "Sync \(chosen.count) item\(chosen.count == 1 ? "" : "s")?"
            var lines: [String] = []
            if trash > 0 { lines.append("\(trash) item\(trash == 1 ? "" : "s") in DEST will be moved to the Trash.") }
            if risky > 0 { lines.append("\(risky) newer item\(risky == 1 ? "" : "s") will be replaced by an older copy.") }
            alert.informativeText = lines.joined(separator: "\n")
            alert.addButton(withTitle: "Sync")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        let steps: [FileOperations.SyncStep] = chosen.map { item in
            let a = left.appendingPathComponent(item.path)
            let b = right.appendingPathComponent(item.path)
            switch item.action {
            case .copyRight: return .copy(a, to: b)
            case .copyLeft: return .copy(b, to: a)
            case .trashRight, .skip: return .trash(b)
            }
        }
        syncButton.isEnabled = false
        summaryLabel.stringValue = "Syncing…"
        FileOperations.shared.enqueueSync(steps)
    }

    @objc private func closeWindow() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        cancelFlagBox?.cancel()
        if let finishObserver { NotificationCenter.default.removeObserver(finishObserver) }
        Self.open.remove(self)
    }
}

final class SyncTableView: NSTableView {
    var onKey: (NSEvent) -> Bool = { _ in false }

    override func keyDown(with event: NSEvent) {
        if onKey(event) { return }
        super.keyDown(with: event)
    }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isCancelled: Bool { lock.withLock { value } }
    func cancel() { lock.withLock { value = true } }
}
