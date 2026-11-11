import AppKit

protocol ListerHost: AnyObject {
    func listerDidBecomeActive(_ lister: ListerViewController)
    func otherLister(of lister: ListerViewController) -> ListerViewController
    func switchLister(from lister: ListerViewController)
    func listerDidNavigate(_ lister: ListerViewController)
}

/// One directory view: role badge, navigation, path bar, file table, status line.
final class ListerViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    enum Role { case source, dest, off }

    weak var host: ListerHost?
    let side: String
    var role: Role = .off { didSet { updateBadge() } }

    private(set) var directory: URL
    private(set) var items: [FileItem] = []
    private var backStack: [URL] = []
    private var forwardStack: [URL] = []
    private let watcher = DirectoryWatcher()
    private var loadGeneration = 0
    private var reloadPending = false
    private var renamingRow: Int?
    private var freeSpace: Int64?
    private var loadError: String?

    private let badge = NSTextField(labelWithString: "")
    private let pathBar = PathBar()
    let table = FileTableView()
    private let statusLabel = NSTextField(labelWithString: "")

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

    init(side: String, directory: URL) {
        self.side = side
        self.directory = directory
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    var selectedItems: [FileItem] { table.selectedRowIndexes.compactMap { items.indices.contains($0) ? items[$0] : nil } }
    var selectedURLs: [URL] { selectedItems.map(\.url) }

    // MARK: - Layout

    override func loadView() {
        let root = ListerRootView()
        root.onMouseDown = { [weak self] in self?.focusTable() }

        badge.font = .systemFont(ofSize: 10, weight: .bold)
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 4
        badge.textColor = .white

        let back = navButton("chevron.left", "Back (⌘[)", #selector(goBack(_:)))
        let forward = navButton("chevron.right", "Forward (⌘])", #selector(goForward(_:)))
        let up = navButton("arrow.up", "Parent folder (⌫)", #selector(goUp(_:)))

        pathBar.onNavigate = { [weak self] text in self?.go(toTyped: text) }
        pathBar.onFinish = { [weak self] in self?.focusTable() }
        pathBar.onBeginEditing = { [weak self] in
            guard let self else { return }
            self.host?.listerDidBecomeActive(self)
        }

        let header = NSStackView(views: [badge, back, forward, up, pathBar])
        header.spacing = 4
        header.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)

        setUpTable()
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true

        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        let footer = NSStackView(views: [statusLabel])
        footer.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)

        let stack = NSStackView(views: [header, scroll, footer])
        stack.orientation = .vertical
        stack.spacing = 0
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            badge.widthAnchor.constraint(equalToConstant: 52),
            badge.heightAnchor.constraint(equalToConstant: 18),
        ])
        root.frame = NSRect(x: 0, y: 0, width: 500, height: 600)
        view = root
        updateBadge()

        watcher.onChange = { [weak self] in self?.scheduleReload() }
        NotificationCenter.default.addObserver(forName: Prefs.changed, object: nil, queue: .main) { [weak self] _ in
            self?.applySortFromPrefs()
            self?.reload()
        }
        NotificationCenter.default.addObserver(forName: FileOperations.didFinish, object: nil, queue: .main) { [weak self] _ in
            self?.reload()
        }
        navigate(to: directory, recordHistory: false)
    }

    private func navButton(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip)!,
                              target: self, action: action)
        button.bezelStyle = .accessoryBarAction
        button.isBordered = false
        button.toolTip = tip
        return button
    }

    private func setUpTable() {
        table.lister = self
        table.style = .fullWidth
        table.rowHeight = 20
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        table.registerForDraggedTypes([.fileURL])
        table.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: false)
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)

        for (id, title, width) in [("name", "Name", 280.0), ("size", "Size", 80.0),
                                   ("date", "Modified", 140.0), ("kind", "Kind", 120.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = 40
            column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: true)
            if id == "size" { column.headerCell.alignment = .right }
            table.addTableColumn(column)
        }
        table.autosaveName = "lister.\(side)"
        table.autosaveTableColumns = true
        applySortFromPrefs()
    }

    private func applySortFromPrefs() {
        let sort = Prefs.sort
        let descriptor = NSSortDescriptor(key: sort.key, ascending: sort.ascending)
        if table.sortDescriptors.first != descriptor { table.sortDescriptors = [descriptor] }
    }

    private func updateBadge() {
        switch role {
        case .source:
            badge.stringValue = "SOURCE"
            badge.layer?.backgroundColor = NSColor.systemBlue.cgColor
        case .dest:
            badge.stringValue = "DEST"
            badge.layer?.backgroundColor = NSColor.systemOrange.cgColor
        case .off:
            badge.stringValue = "OFF"
            badge.layer?.backgroundColor = NSColor.systemGray.cgColor
        }
    }

    func focusTable() {
        view.window?.makeFirstResponder(table)
    }

    func didBecomeActive() {
        host?.listerDidBecomeActive(self)
    }

    // MARK: - Navigation

    func navigate(to url: URL, select name: String? = nil, recordHistory: Bool = true) {
        let url = url.standardizedFileURL
        if recordHistory, url.path != directory.path {
            backStack.append(directory)
            forwardStack.removeAll()
        }
        directory = url
        pathBar.url = url
        watcher.watch(url)
        Prefs.setLastPath(url.path, side)
        reload(selecting: name.map { [$0] } ?? [], scrollToTop: true)
        host?.listerDidNavigate(self)
    }

    func go(toTyped text: String) {
        var path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.hasPrefix("file://"), let url = URL(string: path) { path = url.path }
        path = (path as NSString).expandingTildeInPath
        if !path.hasPrefix("/") { path = directory.appendingPathComponent(path).path }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            NSSound.beep()
            showStatus("No such file or folder: \(url.path)")
            return
        }
        if isDirectory.boolValue {
            navigate(to: url)
        } else {
            navigate(to: url.deletingLastPathComponent(), select: url.lastPathComponent)
        }
    }

    @objc func goUp(_ sender: Any?) {
        guard directory.path != "/" else { return }
        navigate(to: directory.deletingLastPathComponent(), select: directory.lastPathComponent)
    }

    @objc func goBack(_ sender: Any?) {
        guard let previous = backStack.popLast() else { return NSSound.beep() }
        forwardStack.append(directory)
        navigate(to: previous, recordHistory: false)
    }

    @objc func goForward(_ sender: Any?) {
        guard let next = forwardStack.popLast() else { return NSSound.beep() }
        backStack.append(directory)
        navigate(to: next, recordHistory: false)
    }

    @objc func goHome(_ sender: Any?) { navigate(to: URL(fileURLWithPath: NSHomeDirectory())) }
    @objc func goRoot(_ sender: Any?) { navigate(to: URL(fileURLWithPath: "/")) }
    @objc func editPath(_ sender: Any?) { pathBar.beginEditing() }
    @objc func refresh(_ sender: Any?) { reload() }

    @objc func doubleClicked() {
        guard table.clickedRow >= 0 else { return }
        openSelection()
    }

    @objc func openSelection(_ sender: Any? = nil) {
        let selected = selectedItems
        if selected.count == 1, selected[0].isDirectory {
            navigate(to: selected[0].url)
            return
        }
        for item in selected where !item.isDirectory { NSWorkspace.shared.open(item.url) }
    }

    @objc func showPackageContents(_ sender: Any?) {
        guard let item = selectedItems.first, item.isPackage else { return }
        navigate(to: item.url)
    }

    func middleClick(row: Int) {
        guard items.indices.contains(row) else { return }
        let item = items[row]
        if item.isDirectory {
            host?.otherLister(of: self).navigate(to: item.url)
        } else {
            NSWorkspace.shared.open(item.url)
        }
    }

    // MARK: - Loading

    private func scheduleReload() {
        guard !reloadPending else { return }
        reloadPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.reloadPending = false
            self.reload()
        }
    }

    func reload(selecting names: [String]? = nil, scrollToTop: Bool = false) {
        if renamingRow != nil { return scheduleReload() }
        loadGeneration += 1
        let generation = loadGeneration
        let directory = directory
        let showHidden = Prefs.showHidden
        let keep = names ?? selectedItems.map(\.name)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try FileItem.load(directory, showHidden: showHidden) }
            let free = (try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage
            DispatchQueue.main.async {
                guard let self, generation == self.loadGeneration else { return }
                self.freeSpace = free
                self.apply(result, selecting: Set(keep), scrollToTop: scrollToTop)
            }
        }
    }

    private func apply(_ result: Result<[FileItem], Error>, selecting names: Set<String>, scrollToTop: Bool) {
        switch result {
        case .success(let loaded):
            loadError = nil
            let sort = Prefs.sort
            items = FileItem.sorted(loaded, key: sort.key, ascending: sort.ascending, foldersFirst: Prefs.foldersFirst)
        case .failure(let error):
            items = []
            loadError = (error as NSError).localizedFailureReason ?? error.localizedDescription
        }
        table.reloadData()
        let rows = IndexSet(items.indices.filter { names.contains(items[$0].name) })
        table.selectRowIndexes(rows, byExtendingSelection: false)
        if let first = rows.first {
            table.scrollRowToVisible(first)
        } else if scrollToTop {
            table.scrollRowToVisible(0)
        }
        updateStatus()
    }

    private func updateStatus() {
        if let loadError { return showStatus("⚠︎ \(loadError)") }
        let selected = selectedItems
        var parts = ["\(items.count) items"]
        if !selected.isEmpty {
            let bytes = selected.compactMap(\.size).reduce(0, +)
            parts.append("\(selected.count) selected (\(Self.byteFormatter.string(fromByteCount: bytes)))")
        }
        if let freeSpace { parts.append("\(Self.byteFormatter.string(fromByteCount: freeSpace)) free") }
        showStatus(parts.joined(separator: " · "))
    }

    private func showStatus(_ text: String) {
        statusLabel.stringValue = text
    }

    // MARK: - Table data

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column, items.indices.contains(row) else { return nil }
        let item = items[row]
        let id = column.identifier
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView
            ?? makeCell(id, withIcon: id.rawValue == "name")
        let text: String
        switch id.rawValue {
        case "name":
            text = item.name
            cell.imageView?.image = Icons.icon(for: item)
            let size = NSFont.systemFontSize
            cell.textField?.font = item.isSymlink
                ? NSFontManager.shared.convert(.systemFont(ofSize: size), toHaveTrait: .italicFontMask)
                : .systemFont(ofSize: size)
        case "size": text = item.size.map { Self.byteFormatter.string(fromByteCount: $0) } ?? "—"
        case "date": text = item.modified.map { Self.dateFormatter.string(from: $0) } ?? ""
        default: text = item.kind
        }
        cell.textField?.stringValue = text
        cell.alphaValue = FileClipboard.isCut(item.url) ? 0.45 : 1
        return cell
    }

    private func makeCell(_ id: NSUserInterfaceItemIdentifier, withIcon: Bool) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let field = NSTextField(labelWithString: "")
        field.lineBreakMode = .byTruncatingMiddle
        field.translatesAutoresizingMaskIntoConstraints = false
        if id.rawValue == "size" { field.alignment = .right }
        if id.rawValue != "name" { field.textColor = .secondaryLabelColor }
        cell.addSubview(field)
        cell.textField = field
        var constraints = [
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
        ]
        if withIcon {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(image)
            cell.imageView = image
            constraints += [
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 16),
                image.heightAnchor.constraint(equalToConstant: 16),
                field.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 4),
            ]
        } else {
            constraints.append(field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2))
        }
        NSLayoutConstraint.activate(constraints)
        return cell
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let descriptor = tableView.sortDescriptors.first, let key = descriptor.key else { return }
        let current = Prefs.sort
        if current.key != key || current.ascending != descriptor.ascending {
            Prefs.sort = (key, descriptor.ascending)
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateStatus()
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor column: NSTableColumn?, row: Int) -> String? {
        column?.identifier.rawValue == "name" ? items[row].name : nil
    }

    // MARK: - Drag and drop

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        items[row].url as NSURL
    }

    private func dropTarget(row: Int, operation: NSTableView.DropOperation) -> URL {
        if operation == .on, items.indices.contains(row), items[row].isDirectory { return items[row].url }
        return directory
    }

    private func draggedURLs(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                            options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    /// Finder conventions: move within a volume, copy across; ⌥ forces copy, ⌘ forces move.
    private func dragOperation(_ info: NSDraggingInfo, urls: [URL], target: URL) -> NSDragOperation {
        let mask = info.draggingSourceOperationMask
        let flags = NSEvent.modifierFlags
        if flags.contains(.option), mask.contains(.copy) { return .copy }
        if flags.contains(.command), mask.contains(.move) { return .move }
        let volume = { (url: URL) in (try? url.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject }
        let sameVolume = urls.first.map { volume($0) == volume(target) } ?? false
        if sameVolume, mask.contains(.move) { return .move }
        return mask.contains(.copy) ? .copy : (mask.contains(.generic) ? .copy : [])
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
        let target = dropTarget(row: row, operation: operation)
        if target == directory { tableView.setDropRow(-1, dropOperation: .on) }
        let urls = draggedURLs(info)
        let pointless = urls.allSatisfy {
            $0.deletingLastPathComponent().standardizedFileURL.path == target.standardizedFileURL.path
                || $0.standardizedFileURL == target.standardizedFileURL
        }
        guard !urls.isEmpty, !pointless else { return [] }
        return dragOperation(info, urls: urls, target: target)
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        let target = dropTarget(row: row, operation: dropOperation)
        let urls = draggedURLs(info)
        switch dragOperation(info, urls: urls, target: target) {
        case .move: FileOperations.shared.enqueue(.move, urls, to: target)
        case .copy: FileOperations.shared.enqueue(.copy, urls, to: target)
        default: return false
        }
        return true
    }

    // MARK: - Keyboard

    func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])
        switch (Int(event.keyCode), flags) {
        case (36, []), (76, []), (125, .command):       // Return, keypad Enter, ⌘↓
            openSelection()
        case (51, []), (126, .command), (126, .option): // ⌫, ⌘↑, ⌥↑
            goUp(nil)
        case (123, .option): goBack(nil)                // ⌥←
        case (124, .option): goForward(nil)             // ⌥→
        case (117, []), (51, .command):                 // ⌦, ⌘⌫
            trashSelection(nil)
        case (117, .shift), (51, [.command, .option]):  // ⇧⌦, ⌥⌘⌫
            deleteSelection(nil)
        case (48, []):                                  // Tab
            host?.switchLister(from: self)
        case (53, []):                                  // Esc
            table.deselectAll(nil)
        default:
            return false
        }
        return true
    }

    // MARK: - File commands

    @objc func trashSelection(_ sender: Any?) {
        FileOperations.shared.enqueue(.trash, selectedURLs)
    }

    @objc func deleteSelection(_ sender: Any?) {
        let urls = selectedURLs
        guard !urls.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = urls.count == 1
            ? "Permanently delete “\(urls[0].lastPathComponent)”?"
            : "Permanently delete \(urls.count) items?"
        alert.informativeText = "This can't be undone."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        FileOperations.shared.enqueue(.delete, urls)
    }

    @objc func cut(_ sender: Any?) {
        guard !selectedURLs.isEmpty else { return NSSound.beep() }
        FileClipboard.put(selectedURLs, cut: true)
        table.enumerateAvailableRowViews { _, row in self.refreshCutState(row) }
    }

    @objc func copy(_ sender: Any?) {
        guard !selectedURLs.isEmpty else { return NSSound.beep() }
        FileClipboard.put(selectedURLs, cut: false)
        table.enumerateAvailableRowViews { _, row in self.refreshCutState(row) }
    }

    private func refreshCutState(_ row: Int) {
        guard items.indices.contains(row), let rowView = table.rowView(atRow: row, makeIfNecessary: false) else { return }
        let alpha: CGFloat = FileClipboard.isCut(items[row].url) ? 0.45 : 1
        for index in 0..<rowView.numberOfColumns { (rowView.view(atColumn: index) as? NSView)?.alphaValue = alpha }
    }

    @objc func paste(_ sender: Any?) {
        guard let (urls, cut) = FileClipboard.contents() else { return NSSound.beep() }
        FileOperations.shared.enqueue(cut ? .move : .copy, urls, to: directory)
        if cut {
            FileClipboard.clearCut()
            NSPasteboard.general.clearContents()
        }
    }

    @objc func copyPath(_ sender: Any?) {
        let paths = selectedURLs.isEmpty ? [directory.path] : selectedURLs.map(\.path)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }

    @objc func revealInFinder(_ sender: Any?) {
        NSWorkspace.shared.activateFileViewerSelecting(selectedURLs.isEmpty ? [directory] : selectedURLs)
    }

    @objc func newFolder(_ sender: Any?) {
        guard let name = prompt("New Folder", message: "Name for the new folder in \(directory.lastPathComponent):",
                                defaultValue: "New Folder") else { return }
        createFolder(name)
    }

    func createFolder(_ name: String) {
        do {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(name),
                                                    withIntermediateDirectories: true)
            reload(selecting: [name.components(separatedBy: "/")[0]])
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    /// Selects (or deselects) names matching any of the `;`-separated globs.
    func select(matching globs: String, select: Bool) {
        let patterns = globs.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !patterns.isEmpty else { return }
        let rows = IndexSet(items.indices.filter { row in
            patterns.contains { fnmatch($0, items[row].name, FNM_CASEFOLD) == 0 }
        })
        if select {
            table.selectRowIndexes(rows, byExtendingSelection: true)
            if let first = rows.first { table.scrollRowToVisible(first) }
        } else {
            rows.forEach { table.deselectRow($0) }
        }
    }

    func invertSelection() {
        let all = IndexSet(items.indices)
        table.selectRowIndexes(all.subtracting(table.selectedRowIndexes), byExtendingSelection: false)
    }

    func prompt(_ title: String, message: String, defaultValue: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: defaultValue)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let value = field.stringValue.trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    // MARK: - Inline rename

    @objc func rename(_ sender: Any?) {
        guard table.selectedRowIndexes.count == 1, let row = table.selectedRowIndexes.first,
              let nameColumn = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == "name" }),
              let cell = table.view(atColumn: nameColumn, row: row, makeIfNecessary: true) as? NSTableCellView,
              let field = cell.textField else { return NSSound.beep() }
        renamingRow = row
        field.isEditable = true
        field.delegate = self
        view.window?.makeFirstResponder(field)
        let name = items[row].name as NSString
        let ext = name.pathExtension as NSString
        let length = items[row].isDirectory || ext.length == 0 ? name.length : name.length - ext.length - 1
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: length)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)), let row = renamingRow else { return false }
        (control as? NSTextField)?.stringValue = items[row].name
        focusTable()
        return true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, let row = renamingRow else { return }
        renamingRow = nil
        field.isEditable = false
        let item = items[row]
        let newName = field.stringValue
        defer { focusTable() }
        guard newName != item.name, !newName.isEmpty else {
            field.stringValue = item.name
            return
        }
        guard !newName.contains("/") else {
            field.stringValue = item.name
            NSSound.beep()
            return
        }
        let target = directory.appendingPathComponent(newName)
        do {
            if FileOperations.exists(target) && newName.lowercased() != item.name.lowercased() {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: target.path])
            }
            try FileManager.default.moveItem(at: item.url, to: target)
            reload(selecting: [newName])
        } catch {
            field.stringValue = item.name
            NSAlert(error: error).runModal()
        }
    }

    // MARK: - Context menu

    func contextMenu() -> NSMenu {
        let menu = NSMenu()
        let selected = selectedItems
        func add(_ title: String, _ action: Selector) {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        }
        if !selected.isEmpty {
            add("Open", #selector(openSelection(_:)))
            if selected.count == 1, selected[0].isPackage { add("Show Package Contents", #selector(showPackageContents(_:))) }
            menu.addItem(.separator())
            add("Copy to Dest", #selector(MainWindowController.copyToDest(_:)))
            add("Move to Dest", #selector(MainWindowController.moveToDest(_:)))
            add("Rename", #selector(rename(_:)))
            menu.addItem(.separator())
            add("Cut", #selector(cut(_:)))
            add("Copy", #selector(copy(_:)))
        }
        add("Paste", #selector(paste(_:)))
        menu.addItem(.separator())
        add("Copy Path", #selector(copyPath(_:)))
        add("New Folder", #selector(newFolder(_:)))
        add("Open Terminal Here", #selector(MainWindowController.openTerminal(_:)))
        add("Reveal in Finder", #selector(revealInFinder(_:)))
        if !selected.isEmpty {
            menu.addItem(.separator())
            add("Move to Trash", #selector(trashSelection(_:)))
        }
        return menu
    }
}

/// Clicking anywhere in a lister (header, footer, empty space) makes it SOURCE.
final class ListerRootView: NSView {
    var onMouseDown: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if hit != nil, let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .rightMouseDown {
            if !(hit is NSTextView || hit is NSTextField || hit is NSTableView) { onMouseDown?() }
        }
        return hit
    }
}

final class FileTableView: NSTableView {
    weak var lister: ListerViewController?

    override func keyDown(with event: NSEvent) {
        if lister?.handleKey(event) == true { return }
        super.keyDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { lister?.didBecomeActive() }
        return accepted
    }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseDown(with: event) }
        lister?.middleClick(row: row(at: convert(event.locationInWindow, from: nil)))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0, !selectedRowIndexes.contains(row) {
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else if row < 0 {
            deselectAll(nil)
        }
        return lister?.contextMenu()
    }
}
