import AppKit
import Quartz
import UniformTypeIdentifiers

protocol ListerHost: AnyObject {
    func listerDidBecomeActive(_ lister: ListerViewController)
    func otherLister(of lister: ListerViewController) -> ListerViewController?
    func switchLister(from lister: ListerViewController)
    func listerDidNavigate(_ lister: ListerViewController)
    func runCommand(_ command: String, mode: Config.RunMode, selection: [URL], target: URL?)
}

/// One directory view: role badge, navigation, path bar, file table, status line.
final class ListerViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate,
                                  NSFilePromiseProviderDelegate {
    enum Role { case source, dest, off }

    weak var host: ListerHost?
    private let autosaveName: String
    var role: Role = .off { didSet { updateBadge() } }

    private(set) var directory: URL
    /// Set while browsing inside an archive (read-only).
    private(set) var archiveLocation: (archive: URL, inner: String)?
    /// Set while browsing an SFTP server.
    var remote: (host: RemoteHost, path: String)? { Remote.split(directory) }
    /// A real folder for shells and terminals: the archive's folder when inside
    /// one, and your home folder for remote listers.
    var realDirectory: URL {
        if remote != nil { return URL(fileURLWithPath: NSHomeDirectory()) }
        return archiveLocation?.archive.deletingLastPathComponent() ?? directory
    }
    private var previewURLs: [URL]?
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
    private var header = NSStackView()
    private let pathBar = PathBar()
    let table = FileTableView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let filterField = NSSearchField()
    /// Everything in the folder; `items` is this after the quick filter.
    private(set) var allItems: [FileItem] = []
    /// Set by Compare; cleared whenever the folder reloads.
    private var compareMarks: [String: FolderCompare.State] = [:]
    private var compareSummary: String?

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

    init(directory: URL, autosaveName: String) {
        self.autosaveName = autosaveName
        self.directory = directory
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    var selectedItems: [FileItem] { table.selectedRowIndexes.compactMap { items.indices.contains($0) ? items[$0] : nil } }
    var selectedURLs: [URL] { selectedItems.map(\.url) }

    // MARK: - Layout

    override func loadView() {
        let root = ListerRootView()
        root.onMouseDown = { [weak self] hit in
            guard let self else { return }
            // Opus style: only the badge or the bare header makes this lister
            // SOURCE; anywhere else just gives it the keyboard.
            if hit === self.badge || hit === self.header { self.makeSource() }
            self.focusTable()
        }
        badge.toolTip = "Click to make this lister SOURCE (Tab swaps)"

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
        header = NSStackView(views: [badge, back, forward, up, pathBar])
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
        filterField.placeholderString = "Filter (text or glob)"
        filterField.controlSize = .small
        filterField.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        filterField.delegate = self
        filterField.sendsSearchStringImmediately = true
        filterField.isHidden = true
        filterField.widthAnchor.constraint(equalToConstant: 180).isActive = true
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [statusLabel, NSView(), filterField])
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
        table.registerForDraggedTypes([.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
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
        table.autosaveName = "lister.\(autosaveName)"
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

    /// The table got the keyboard. Browsing or selecting in DEST leaves it DEST
    /// (only the badge, the header or Tab swap sides), but a lister that's
    /// neither, such as one in another window, takes over as SOURCE.
    func didBecomeActive() {
        if role == .off { makeSource() }
    }

    func makeSource() {
        host?.listerDidBecomeActive(self)
    }

    // MARK: - Navigation

    func navigate(to url: URL, select name: String? = nil, recordHistory: Bool = true) {
        let url = url.isFileURL ? url.standardizedFileURL : url.standardized
        if recordHistory, Remote.storable(url) != Remote.storable(directory) {
            backStack.append(directory)
            forwardStack.removeAll()
        }
        directory = url
        archiveLocation = ArchiveSupport.split(url)
        pathBar.url = url
        if url.isFileURL { watcher.watch(archiveLocation?.archive ?? url) } else { watcher.stop() }
        clearFilter()
        reload(selecting: name.map { [$0] } ?? [], scrollToTop: true)
        host?.listerDidNavigate(self)
        NotificationCenter.default.post(name: Session.changed, object: nil)
    }

    func go(toTyped text: String) {
        var path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if NetworkMounts.isShareURL(path), let url = URL(string: path) { return mountShare(url) }
        // Remote: "sftp://…", "host:path", or any non-file:// path typed in a remote lister.
        if !path.hasPrefix("file://") {
            if let (host, remotePath) = Remote.parse(path), !path.hasPrefix("/"), !path.hasPrefix("~"),
               path.hasPrefix("sftp://") || !FileManager.default.fileExists(atPath: directory.appendingPathComponent(path).path) {
                return goRemote(host, remotePath)
            }
            if let (host, current) = remote {
                return goRemote(host, path.hasPrefix("/") || path.hasPrefix("~") ? path : (current as NSString).appendingPathComponent(path))
            }
        }
        if path.hasPrefix("file://"), let url = URL(string: path) { path = url.path }
        path = (path as NSString).expandingTildeInPath
        if !path.hasPrefix("/") { path = directory.appendingPathComponent(path).path }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        if let (archive, inner) = ArchiveSupport.split(url), let index = try? ArchiveIndex.load(archive) {
            if index.isDirectory(inner) {
                navigate(to: url)
            } else if index.entry(at: inner) != nil {
                navigate(to: url.deletingLastPathComponent(), select: url.lastPathComponent)
            } else {
                NSSound.beep()
                showStatus("Not in \(archive.lastPathComponent): \(inner)")
            }
            return
        }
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

    /// Connects if needed, resolves `path` (empty and "~" mean the remote home)
    /// and shows it, or shows its folder with it selected.
    func goRemote(_ host: RemoteHost, _ path: String) {
        var path = path
        if path.isEmpty || path == "~" { path = "." } else if path.hasPrefix("~/") { path.removeFirst(2) }
        showStatus("Connecting to \(host.destination)…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { () -> (String, Bool) in
                let connection = try SFTPPool.shared.connection(for: host)
                let resolved = try connection.realpath(path)
                return (resolved, try connection.stat(resolved).isDirectory)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let (resolved, isDirectory)):
                    Remote.remember(host)
                    let url = Remote.url(host, resolved)
                    if isDirectory {
                        self.navigate(to: url)
                    } else {
                        self.navigate(to: url.deletingLastPathComponent(), select: url.lastPathComponent)
                    }
                case .failure(let error):
                    NSSound.beep()
                    self.showStatus("⚠︎ \(error.localizedDescription)")
                }
            }
        }
    }

    /// Mounts an smb://, afp:// or nfs:// share through macOS and opens it.
    func mountShare(_ url: URL) {
        showStatus("Connecting to \(url.host ?? url.absoluteString)…")
        NetworkMounts.mount(url) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let folder?):
                Remote.remember(url.absoluteString)
                self.navigate(to: folder)
            case .success(nil):
                self.updateStatus()
            case .failure(let error):
                NSSound.beep()
                self.showStatus("⚠︎ \(error.localizedDescription)")
            }
        }
    }

    @objc func connectToServer(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Connect to Server"
        alert.informativeText = """

            smb://nas.local/share mounts a share through macOS (leave out the share to pick one).
            For SFTP, anything ssh takes: a ~/.ssh/config alias, user@host:/path, or sftp://user@host:port/path.
            The list has recent servers, servers on your network and your ssh config hosts.
            """

        let field = NSComboBox(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
        var choices = Remote.recentServers
        for extra in NetworkBrowser.shared.servers + Remote.configuredHosts() where !choices.contains(extra) {
            choices.append(extra)
        }
        field.addItems(withObjectValues: choices)
        field.completes = true
        field.stringValue = choices.first ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        if NetworkMounts.isShareURL(text), let url = URL(string: text) { return mountShare(url) }
        // A bare name seen on the network only as an SMB server means SMB.
        if !text.contains(":"), NetworkBrowser.shared.onlySMB(text), let url = URL(string: "smb://\(text.contains(".") ? text : text + ".local")") {
            return mountShare(url)
        }
        let target = text.hasPrefix("sftp://") || text.contains(":") ? text : text + ":"
        guard let (host, path) = Remote.parse(target) else { return NSSound.beep() }
        goRemote(host, path)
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
        if selected.count == 1, selected[0].isDirectory || isBrowsableArchive(selected[0]) {
            navigate(to: selected[0].url)
            return
        }
        makeSource()   // opening a file acts from its folder ({s} and friends)
        open(selected.filter { !$0.isDirectory }, using: \.open)
    }

    /// Opens the selected files in View (archive entries and remote files as
    /// local copies). View steps through the rest of the folder by itself.
    @objc func viewSelection(_ sender: Any? = nil) {
        let files = selectedItems.filter { !$0.isDirectory }.map(\.url)
        guard !files.isEmpty else { return NSSound.beep() }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "org.mmga.View") else {
            let alert = NSAlert()
            alert.messageText = "View isn't installed"
            alert.informativeText = "View is a separate viewer app (github.com/slaapliedje/view-mac). Install it to use the View button."
            alert.runModal()
            return
        }
        withRealURLs(files) { urls in
            let configuration = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: configuration) { _, error in
                if let error { DispatchQueue.main.async { NSAlert(error: error).runModal() } }
            }
        }
    }

    private func isBrowsableArchive(_ item: FileItem) -> Bool {
        Config.current.archivesAsFolders && directory.isFileURL && archiveLocation == nil && ArchiveSupport.isArchive(item.url)
    }

    /// Hands real files to `body`, extracting archive entries or downloading
    /// remote files to the cache first. Saved changes to downloaded files are
    /// uploaded again (see `RemoteEdits`).
    func withRealURLs(_ urls: [URL], _ body: @escaping ([URL]) -> Void) {
        guard urls.contains(where: VirtualFiles.isVirtual) else { return body(urls) }
        showStatus(urls.contains(where: Remote.isRemote) ? "Downloading…" : "Extracting…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try VirtualFiles.materialize(urls) }
            DispatchQueue.main.async {
                self?.updateStatus()
                switch result {
                case .success(let real):
                    RemoteEdits.shared.watch(real)
                    body(real)
                case .failure(let error): NSAlert(error: error).runModal()
                }
            }
        }
    }

    /// Archives are read-only; says so and returns false when inside one.
    private func ensureWritable() -> Bool {
        guard let location = archiveLocation else { return true }
        NSSound.beep()
        showStatus("\(location.archive.lastPathComponent) is read-only. Copy files out with F5.")
        return false
    }

    /// Runs each file's filetype command (grouped, so {F} gets them all), or
    /// opens it with its default app when the filetype doesn't say.
    private func open(_ files: [FileItem], using command: KeyPath<Config.FileType, String?>) {
        if archiveLocation != nil || remote != nil {
            return withRealURLs(files.map(\.url)) { [weak self] urls in
                self?.open(urls.compactMap(FileItem.init), using: command)
            }
        }
        var groups: [(Config.FileType, String, [URL])] = []
        for item in files {
            guard let filetype = Config.current.filetype(for: item.url, type: item.type),
                  let text = filetype[keyPath: command] ?? filetype.open,
                  !MainWindowController.isBuiltin(text, named: "open") else {
                NSWorkspace.shared.open(item.url)
                continue
            }
            if let index = groups.firstIndex(where: { $0.0.name == filetype.name && $0.1 == text }) {
                groups[index].2.append(item.url)
            } else {
                groups.append((filetype, text, [item.url]))
            }
        }
        for (filetype, text, urls) in groups {
            host?.runCommand(text, mode: filetype.run, selection: urls, target: nil)
        }
    }

    @objc func showPackageContents(_ sender: Any?) {
        guard let item = selectedItems.first, item.isPackage else { return }
        navigate(to: item.url)
    }

    func middleClick(row: Int) {
        guard items.indices.contains(row) else { return }
        let item = items[row]
        if item.isDirectory {
            guard let other = host?.otherLister(of: self) else { return NSSound.beep() }
            other.navigate(to: item.url)
        } else {
            open([item], using: \.middle)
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
        compareMarks = [:]
        compareSummary = nil
        switch result {
        case .success(let loaded):
            loadError = nil
            let sort = Prefs.sort
            allItems = FileItem.sorted(loaded, key: sort.key, ascending: sort.ascending, foldersFirst: Prefs.foldersFirst)
            items = filtered(allItems)
        case .failure(let error):
            allItems = []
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
        let readOnly = archiveLocation.map { "read-only archive \($0.archive.lastPathComponent)" }
        let selected = selectedItems
        var parts = [items.count == allItems.count ? "\(items.count) items" : "\(items.count) of \(allItems.count) items"]
        if !selected.isEmpty {
            let bytes = selected.compactMap(\.size).reduce(0, +)
            parts.append("\(selected.count) selected (\(Self.byteFormatter.string(fromByteCount: bytes)))")
        }
        if let freeSpace { parts.append("\(Self.byteFormatter.string(fromByteCount: freeSpace)) free") }
        if let readOnly { parts.append(readOnly) }
        if let (host, _) = remote { parts.append("sftp \(host.destination)") }
        if let compareSummary { parts.append(compareSummary) }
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
            cell.textField?.textColor = Self.color(for: compareMarks[item.name])
        case "size":
            text = (item.cloud == .notDownloaded ? "☁︎ " : item.cloud == .downloading ? "↓ " : "")
                + (item.size.map { Self.byteFormatter.string(fromByteCount: $0) } ?? "—")
            cell.toolTip = item.cloud == .notDownloaded ? "In the cloud only; downloads when opened" : nil
        case "date": text = item.modified.map { Self.dateFormatter.string(from: $0) } ?? ""
        default: text = item.kind
        }
        cell.textField?.stringValue = text
        cell.alphaValue = FileClipboard.isCut(item.url) ? 0.45 : 1
        return cell
    }

    static func color(for state: FolderCompare.State?) -> NSColor {
        switch state {
        case nil: return .labelColor
        case .onlyHere: return .systemGreen
        case .newer: return .systemBlue
        case .older: return .systemOrange
        case .differs: return .systemRed
        case .same: return .tertiaryLabelColor
        }
    }

    /// Shows Compare results until the next reload, selecting `names`.
    func showComparison(_ marks: [String: FolderCompare.State], selecting names: Set<String>) {
        compareMarks = marks
        let counts = Dictionary(grouping: marks.values) { $0 }.mapValues(\.count)
        let labels: [(FolderCompare.State, String)] = [
            (.onlyHere, "new"), (.newer, "newer"), (.older, "older"), (.differs, "different"), (.same, "same"),
        ]
        let parts = labels.compactMap { state, label in counts[state].map { "\($0) \(label)" } }
        compareSummary = "Compared: " + (parts.isEmpty ? "nothing to compare" : parts.joined(separator: ", "))
        table.reloadData()
        let rows = IndexSet(items.indices.filter { names.contains(items[$0].name) })
        table.selectRowIndexes(rows, byExtendingSelection: false)
        if let first = rows.first { table.scrollRowToVisible(first) }
        updateStatus()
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
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible,
           panel.dataSource === self {
            withRealURLs(selectedURLs) { [weak self] urls in
                self?.previewURLs = urls
                panel.reloadData()
            }
        }
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor column: NSTableColumn?, row: Int) -> String? {
        column?.identifier.rawValue == "name" ? items[row].name : nil
    }

    // MARK: - Drag and drop

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        let item = items[row]
        guard archiveLocation != nil || remote != nil else { return item.url as NSURL }
        // Archive entries and remote files aren't on disk yet: promise them,
        // extract or download on drop.
        let type = item.isDirectory ? UTType.folder : (item.type ?? .data)
        let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
        provider.userInfo = item.url
        return provider
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (provider.userInfo as? URL)?.lastPathComponent ?? "Untitled"
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        do {
            guard let source = provider.userInfo as? URL else { throw CocoaError(.fileNoSuchFile) }
            let real = try VirtualFiles.materialize([source])[0]
            try FileManager.default.copyItem(at: real, to: url)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }

    private static let promiseQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        return queue
    }()

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { Self.promiseQueue }

    private func promises(_ info: NSDraggingInfo) -> [NSFilePromiseReceiver] {
        info.draggingPasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil)
            as? [NSFilePromiseReceiver] ?? []
    }

    private func dropTarget(row: Int, operation: NSTableView.DropOperation) -> URL {
        if operation == .on, items.indices.contains(row), items[row].isDirectory { return items[row].url }
        return directory
    }

    /// The filetype `drop` command for the file at `row`, if dropping there runs one.
    private func dropCommand(row: Int, operation: NSTableView.DropOperation) -> (Config.FileType, String)? {
        guard operation == .on, items.indices.contains(row), !items[row].isDirectory,
              let filetype = Config.current.filetype(for: items[row].url, type: items[row].type),
              let drop = filetype.drop else { return nil }
        return (filetype, drop)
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
        guard archiveLocation == nil else { return [] }
        if draggedURLs(info).isEmpty, !promises(info).isEmpty {
            guard remote == nil else { return [] }
            if dropTarget(row: row, operation: operation) == directory { tableView.setDropRow(-1, dropOperation: .on) }
            return .copy
        }
        if dropCommand(row: row, operation: operation) != nil {
            return draggedURLs(info).contains(items[row].url) ? [] : .generic
        }
        let target = dropTarget(row: row, operation: operation)
        if target == directory { tableView.setDropRow(-1, dropOperation: .on) }
        let urls = draggedURLs(info)
        let place = { (url: URL) in Remote.storable(url.isFileURL ? url.standardizedFileURL : url.standardized) }
        let pointless = urls.allSatisfy {
            place($0.deletingLastPathComponent()) == place(target) || place($0) == place(target)
        }
        guard !urls.isEmpty, !pointless else { return [] }
        return dragOperation(info, urls: urls, target: target)
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        let urls = draggedURLs(info)
        if urls.isEmpty {
            let receivers = promises(info)
            guard !receivers.isEmpty else { return false }
            let target = dropTarget(row: row, operation: dropOperation)
            for receiver in receivers {
                receiver.receivePromisedFiles(atDestination: target, options: [:], operationQueue: Self.promiseQueue) { _, error in
                    if let error { DispatchQueue.main.async { NSAlert(error: error).runModal() } }
                }
            }
            return true
        }
        if let (filetype, command) = dropCommand(row: row, operation: dropOperation) {
            host?.runCommand(command, mode: filetype.run, selection: urls, target: items[row].url)
            return true
        }
        let target = dropTarget(row: row, operation: dropOperation)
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
        case (49, []):                                  // Space
            toggleQuickLook(nil)
        case (53, []):                                  // Esc
            if filterField.isHidden { table.deselectAll(nil) } else { clearFilter() }
        default:
            return false
        }
        return true
    }

    // MARK: - File commands

    @objc func trashSelection(_ sender: Any?) {
        guard ensureWritable() else { return }
        if remote != nil { return deleteSelection(sender) }
        FileOperations.shared.enqueue(.trash, selectedURLs)
    }

    @objc func deleteSelection(_ sender: Any?) {
        guard ensureWritable() else { return }
        let urls = selectedURLs
        guard !urls.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = urls.count == 1
            ? "Permanently delete “\(urls[0].lastPathComponent)”?"
            : "Permanently delete \(urls.count) items?"
        alert.informativeText = remote == nil ? "This can't be undone." : "Files on a server can't go to the Trash. This can't be undone."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        FileOperations.shared.enqueue(.delete, urls)
    }

    @objc func cut(_ sender: Any?) {
        guard ensureWritable(), !selectedURLs.isEmpty else { return NSSound.beep() }
        if remote != nil {
            NSSound.beep()
            return showStatus("Use F6 to move files off a server.")
        }
        FileClipboard.put(selectedURLs, cut: true)
        table.enumerateAvailableRowViews { _, row in self.refreshCutState(row) }
    }

    @objc func copy(_ sender: Any?) {
        guard !selectedURLs.isEmpty else { return NSSound.beep() }
        withRealURLs(selectedURLs) { [weak self] urls in
            FileClipboard.put(urls, cut: false)
            self?.table.enumerateAvailableRowViews { _, row in self?.refreshCutState(row) }
        }
    }

    private func refreshCutState(_ row: Int) {
        guard items.indices.contains(row), let rowView = table.rowView(atRow: row, makeIfNecessary: false) else { return }
        let alpha: CGFloat = FileClipboard.isCut(items[row].url) ? 0.45 : 1
        for index in 0..<rowView.numberOfColumns { (rowView.view(atColumn: index) as? NSView)?.alphaValue = alpha }
    }

    @objc func paste(_ sender: Any?) {
        guard ensureWritable() else { return }
        guard let (urls, cut) = FileClipboard.contents() else { return NSSound.beep() }
        FileOperations.shared.enqueue(cut ? .move : .copy, urls, to: directory)
        if cut {
            FileClipboard.clearCut()
            NSPasteboard.general.clearContents()
        }
    }

    /// Size and details of the selection, or of this folder if nothing's selected.
    @objc func showProperties(_ sender: Any?) {
        PropertiesWindowController.open(items: selectedItems, folder: directory, insideArchive: archiveLocation != nil)
    }

    @objc func copyPath(_ sender: Any?) {
        let paths = selectedURLs.isEmpty ? [Remote.display(directory)] : selectedURLs.map(Remote.display)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }

    @objc func revealInFinder(_ sender: Any?) {
        if let location = archiveLocation { return NSWorkspace.shared.activateFileViewerSelecting([location.archive]) }
        guard remote == nil else { return NSSound.beep() }
        NSWorkspace.shared.activateFileViewerSelecting(selectedURLs.isEmpty ? [directory] : selectedURLs)
    }

    @objc func newFolder(_ sender: Any?) {
        guard ensureWritable() else { return }
        guard let name = prompt("New Folder", message: "Name for the new folder in \(directory.lastPathComponent):",
                                defaultValue: "New Folder") else { return }
        createFolder(name)
    }

    func createFolder(_ name: String) {
        guard ensureWritable() else { return }
        if let (host, path) = remote {
            let first = name.components(separatedBy: "/")[0]
            return remoteTask(host, { connection in
                try connection.makeDirectories(name.hasPrefix("/") ? name : connection.join(path, name))
            }, then: { [weak self] in self?.reload(selecting: [first]) })
        }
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
        guard ensureWritable() else { return }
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
        if control === filterField {
            switch selector {
            case #selector(NSResponder.cancelOperation(_:)): clearFilter()
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.moveDown(_:)): focusTable()
            default: return false
            }
            return true
        }
        guard selector == #selector(NSResponder.cancelOperation(_:)), let row = renamingRow else { return false }
        (control as? NSTextField)?.stringValue = items[row].name
        focusTable()
        return true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field !== filterField, let row = renamingRow else { return }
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
        if let (host, path) = remote {
            return remoteTask(host, { connection in
                let target = connection.join(path, newName)
                if newName.lowercased() != item.name.lowercased(), try connection.lstatIfExists(target) != nil {
                    throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: target])
                }
                try connection.rename(connection.join(path, item.name), to: target)
            }, then: { [weak self] in self?.reload(selecting: [newName]) },
               failed: { field.stringValue = item.name })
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

    // MARK: - Cloud files

    @objc func downloadNow(_ sender: Any?) {
        let targets = selectedItems.filter { $0.cloud == .notDownloaded }
        guard !targets.isEmpty else { return NSSound.beep() }
        for item in targets {
            do { try FileManager.default.startDownloadingUbiquitousItem(at: item.url) } catch {
                NSAlert(error: error).runModal()
                break
            }
        }
        showStatus("Downloading \(targets.count) item\(targets.count == 1 ? "" : "s")…")
        refreshCloudSoon()
    }

    @objc func removeDownload(_ sender: Any?) {
        let targets = selectedItems.filter { $0.cloud == .downloaded }
        guard !targets.isEmpty else { return NSSound.beep() }
        var problems: [String] = []
        for item in targets {
            do { try FileManager.default.evictUbiquitousItem(at: item.url) } catch {
                problems.append("\(item.name): \(error.localizedDescription)")
            }
        }
        if !problems.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Some downloads couldn't be removed"
            alert.informativeText = problems.prefix(10).joined(separator: "\n")
            alert.runModal()
        }
        refreshCloudSoon()
    }

    /// Cloud providers change download state in the background; look again a few times.
    private func refreshCloudSoon() {
        for delay in [1.0, 3.0, 8.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.reload() }
        }
    }

    /// Runs `work` against the server off the main thread, then `then` (or
    /// shows the error and runs `failed`).
    private func remoteTask(_ host: RemoteHost, _ work: @escaping (SFTPConnection) throws -> Void,
                            then: @escaping () -> Void, failed: @escaping () -> Void = {}) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try work(SFTPPool.shared.connection(for: host)) }
            DispatchQueue.main.async {
                switch result {
                case .success: then()
                case .failure(let error):
                    failed()
                    NSAlert(error: error).runModal()
                }
            }
        }
    }

    // MARK: - Context menu

    private func commonFiletype(_ items: [FileItem]) -> Config.FileType? {
        guard !items.contains(where: \.isDirectory) else { return nil }
        let types = items.map { Config.current.filetype(for: $0.url, type: $0.type) }
        guard let first = types.first ?? nil, types.allSatisfy({ $0?.name == first.name }) else { return nil }
        return first
    }

    @objc func runFiletypeAction(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? CommandBox else { return }
        host?.runCommand(box.command, mode: box.run, selection: selectedURLs, target: nil)
    }

    /// Apps that can open every selected file, default app first.
    private func openWithMenu(for items: [FileItem]) -> NSMenu? {
        // Each lookup costs a LaunchServices query, so skip it for huge selections.
        guard !items.isEmpty, items.count <= 50, !items.contains(where: \.isDirectory), remote == nil else { return nil }
        let workspace = NSWorkspace.shared
        var apps = workspace.urlsForApplications(toOpen: items[0].url)
        for item in items.dropFirst() {
            let more = Set(workspace.urlsForApplications(toOpen: item.url))
            apps = apps.filter(more.contains)
        }
        guard !apps.isEmpty else { return nil }
        let menu = NSMenu()
        let defaultApp = workspace.urlForApplication(toOpen: items[0].url)
        for app in apps.prefix(30) {
            var title = FileManager.default.displayName(atPath: app.path)
            if app == defaultApp { title += " (default)" }
            let item = menu.addItem(withTitle: title, action: #selector(openWith(_:)), keyEquivalent: "")
            item.representedObject = app
            item.target = self
            let icon = workspace.icon(forFile: app.path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            if app == defaultApp { menu.insertItem(menu.items.removeLast(), at: 0) }
        }
        return menu
    }

    @objc private func openWith(_ sender: NSMenuItem) {
        guard let app = sender.representedObject as? URL else { return }
        withRealURLs(selectedURLs) { urls in
            NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    // MARK: - Quick filter

    @objc func showFilter(_ sender: Any?) {
        filterField.isHidden = false
        view.window?.makeFirstResponder(filterField)
    }

    func clearFilter() {
        guard !filterField.isHidden || !filterField.stringValue.isEmpty else { return }
        let hadFocus = view.window?.firstResponder === filterField.currentEditor()
        filterField.stringValue = ""
        filterField.isHidden = true
        applyFilter()
        if hadFocus { focusTable() }
    }

    /// Substring match, or a glob if the text has wildcards. Case-insensitive.
    private func filtered(_ items: [FileItem]) -> [FileItem] {
        let text = filterField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return items }
        if text.contains(where: { "*?[".contains($0) }) {
            return items.filter { fnmatch(text, $0.name, FNM_CASEFOLD) == 0 }
        }
        return items.filter { $0.name.localizedCaseInsensitiveContains(text) }
    }

    private func applyFilter() {
        let selected = Set(selectedItems.map(\.name))
        items = filtered(allItems)
        table.reloadData()
        table.selectRowIndexes(IndexSet(items.indices.filter { selected.contains(items[$0].name) }),
                               byExtendingSelection: false)
        updateStatus()
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSSearchField === filterField { applyFilter() }
    }

    // MARK: - Quick Look

    @objc func toggleQuickLook(_ sender: Any?) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if QLPreviewPanel.sharedPreviewPanelExists() && panel.isVisible {
            panel.orderOut(nil)
        } else if !selectedURLs.isEmpty {
            withRealURLs(selectedURLs) { [weak self] urls in
                self?.previewURLs = urls
                panel.makeKeyAndOrderFront(nil)
            }
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }

    func contextMenu() -> NSMenu {
        let menu = NSMenu()
        let selected = selectedItems
        func add(_ title: String, _ action: Selector) {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        }
        if !selected.isEmpty {
            add("Open", #selector(openSelection(_:)))
            if let openWith = openWithMenu(for: selected) {
                let item = menu.addItem(withTitle: "Open With", action: nil, keyEquivalent: "")
                item.submenu = openWith
            }
            if selected.count == 1, selected[0].isPackage { add("Show Package Contents", #selector(showPackageContents(_:))) }
            add("Quick Look", #selector(toggleQuickLook(_:)))
            if selected.contains(where: { !$0.isDirectory }) { add("View", #selector(viewSelection(_:))) }
            menu.addItem(withTitle: "Ask Claude", action: #selector(MainWindowController.askClaude(_:)), keyEquivalent: "")
            if selected.contains(where: { $0.cloud == .notDownloaded }) { add("Download Now", #selector(downloadNow(_:))) }
            if selected.contains(where: { $0.cloud == .downloaded }) { add("Remove Download", #selector(removeDownload(_:))) }
            if let filetype = commonFiletype(selected), !filetype.actions.isEmpty {
                menu.addItem(.separator())
                let header = menu.addItem(withTitle: filetype.name, action: nil, keyEquivalent: "")
                header.isEnabled = false
                for action in filetype.actions {
                    let item = menu.addItem(withTitle: action.label, action: #selector(runFiletypeAction(_:)),
                                            keyEquivalent: "")
                    item.representedObject = CommandBox(action.command, action.run)
                    item.toolTip = action.command
                    item.indentationLevel = 1
                }
            }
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
        menu.addItem(.separator())
        add("Properties…", #selector(showProperties(_:)))
        return menu
    }
}

/// Reports clicks on a lister's chrome (header, footer, empty space) with the
/// view that was hit; text fields and the table handle their own clicks.
final class ListerRootView: NSView {
    var onMouseDown: ((NSView) -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if let hit, let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .rightMouseDown {
            let editable = (hit as? NSTextField)?.isEditable == true
            if !(hit is NSTextView || editable || hit is NSTableView) { onMouseDown?(hit) }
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

extension ListerViewController: QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private var previewItems: [URL] { previewURLs ?? selectedURLs }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewItems.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        previewItems[index] as NSURL
    }

    /// Arrow keys in the panel move the selection in the list.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        table.keyDown(with: event)
        return true
    }
}
