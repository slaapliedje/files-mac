import AppKit

/// What a recursive scan has found so far.
struct PropertiesTotals {
    var bytes: Int64 = 0
    /// Nil where the size on disk can't be known (servers, archives).
    var onDisk: Int64?
    var files = 0
    var folders = 0
    /// Selected folders, which are counted in `folders` but aren't "contents".
    var rootFolders = 0
    /// Placeholders: files have a size, folders' contents aren't known yet.
    var cloudFiles = 0
    var cloudFolders = 0
    var unreadable = 0
    var otherVolumes = 0
    var firstError: String?
}

/// Adds up files and folders on disk, on a server or inside an archive.
final class PropertiesScan {
    private struct Inode: Hashable {
        let device: Int32
        let number: UInt64
    }

    private var totals = PropertiesTotals()
    private var seenLinks: Set<Inode> = []
    private var visited = 0
    private let isCancelled: () -> Bool
    private let update: (PropertiesTotals) -> Void

    private init(isCancelled: @escaping () -> Bool, update: @escaping (PropertiesTotals) -> Void) {
        self.isCancelled = isCancelled
        self.update = update
    }

    /// `insideArchive` says an archive's own URL means its contents (a lister
    /// at the archive's root); from outside, an archive is just a file.
    static func run(_ urls: [URL], insideArchive: Bool = false, isCancelled: @escaping () -> Bool = { false },
                    update: @escaping (PropertiesTotals) -> Void = { _ in }) -> PropertiesTotals {
        let scan = PropertiesScan(isCancelled: isCancelled, update: update)
        for url in urls where !isCancelled() {
            if let (host, path) = Remote.split(url) {
                scan.scanRemote(host, path)
            } else if let (archive, inner) = ArchiveSupport.split(url), !inner.isEmpty || insideArchive {
                scan.scanArchive(archive, inner)
            } else {
                scan.totals.onDisk = scan.totals.onDisk ?? 0
                scan.scanLocal(url)
            }
        }
        return scan.totals
    }

    /// False once cancelled. Reports every so often.
    private func tick() -> Bool {
        visited += 1
        guard visited & 0x3ff == 0 else { return true }
        if isCancelled() { return false }
        update(totals)
        return true
    }

    private func fail(_ error: Error) {
        totals.unreadable += 1
        if totals.firstError == nil { totals.firstError = error.localizedDescription }
    }

    // MARK: - Local

    /// Doesn't follow symlinks, cross onto other volumes, or read folders
    /// that are cloud placeholders: listing one would make the provider fetch it.
    private func scanLocal(_ url: URL) {
        var paths: [UnsafeMutablePointer<CChar>?] = [strdup(url.path), nil]
        defer { free(paths[0]) }
        guard let tree = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else {
            totals.unreadable += 1
            return
        }
        defer { fts_close(tree) }
        var rootDevice: Int32?
        while let entry = fts_read(tree) {
            guard tick() else { return }
            let info = Int32(entry.pointee.fts_info)
            if info == FTS_DP || info == FTS_DC { continue }
            guard info != FTS_DNR, info != FTS_ERR, info != FTS_NS, let stat = entry.pointee.fts_statp?.pointee else {
                totals.unreadable += 1
                continue
            }
            if rootDevice == nil { rootDevice = stat.st_dev }
            let isPlaceholder = stat.st_flags & UInt32(SF_DATALESS) != 0
            if info == FTS_D {
                if stat.st_dev != rootDevice {
                    totals.otherVolumes += 1
                    fts_set(tree, entry, FTS_SKIP)
                    continue
                }
                totals.folders += 1
                if entry.pointee.fts_level == FTS_ROOTLEVEL { totals.rootFolders += 1 }
                totals.onDisk! += Int64(stat.st_blocks) * 512
                if isPlaceholder {
                    totals.cloudFolders += 1
                    fts_set(tree, entry, FTS_SKIP)
                }
                continue
            }
            totals.files += 1
            if isPlaceholder { totals.cloudFiles += 1 }
            // Hard links are one file on disk, however many names it has.
            if stat.st_nlink > 1, !seenLinks.insert(Inode(device: stat.st_dev, number: stat.st_ino)).inserted { continue }
            totals.bytes += Int64(stat.st_size)
            totals.onDisk! += Int64(stat.st_blocks) * 512
        }
    }

    // MARK: - Remote

    private func scanRemote(_ host: RemoteHost, _ path: String) {
        do {
            let connection = try SFTPPool.shared.connection(for: host)
            let attributes = try connection.lstat(path)
            if attributes.isDirectory { totals.rootFolders += 1 }
            walkRemote(connection, path, attributes)
        } catch {
            fail(error)
        }
    }

    private func walkRemote(_ connection: SFTPConnection, _ path: String, _ attributes: SFTPAttributes) {
        guard tick() else { return }
        guard attributes.isDirectory else {
            totals.files += 1
            totals.bytes += Int64(attributes.size ?? 0)
            return
        }
        totals.folders += 1
        do {
            for entry in try connection.list(path) {
                walkRemote(connection, connection.join(path, entry.name), entry.attributes)
            }
        } catch {
            fail(error)
        }
    }

    // MARK: - Archive

    private func scanArchive(_ archive: URL, _ inner: String) {
        do {
            let index = try ArchiveIndex.load(archive)
            if index.isDirectory(inner) {
                totals.rootFolders += 1
                walkArchive(index, inner)
            } else if let entry = index.entry(at: inner) {
                totals.files += 1
                totals.bytes += entry.size
            }
        } catch {
            fail(error)
        }
    }

    private func walkArchive(_ index: ArchiveIndex, _ inner: String) {
        guard tick() else { return }
        totals.folders += 1
        for entry in index.children[inner] ?? [] {
            if entry.isDirectory {
                walkArchive(index, entry.path)
            } else {
                totals.files += 1
                totals.bytes += entry.size
            }
        }
    }
}

/// Facts about one item that don't need a scan.
struct PropertiesDetails {
    var created: Date?
    var modified: Date?
    var mode: UInt32?
    var owner: String?
    var linkTarget: String?

    static func load(_ url: URL) -> PropertiesDetails {
        var details = PropertiesDetails()
        if let (host, path) = Remote.split(url) {
            guard let connection = try? SFTPPool.shared.connection(for: host),
                  let attributes = try? connection.lstat(path) else { return details }
            details.modified = attributes.modified
            details.mode = attributes.permissions
            if attributes.isSymlink { details.linkTarget = try? connection.readlink(path) }
            return details
        }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return details }
        details.created = Date(timeIntervalSince1970: TimeInterval(info.st_birthtimespec.tv_sec))
        details.modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
        details.mode = UInt32(info.st_mode)
        let user = getpwuid(info.st_uid).map { String(cString: $0.pointee.pw_name) } ?? String(info.st_uid)
        let group = getgrgid(info.st_gid).map { String(cString: $0.pointee.gr_name) } ?? String(info.st_gid)
        details.owner = "\(user):\(group)"
        if info.st_mode & S_IFMT == S_IFLNK {
            details.linkTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
        }
        return details
    }

    /// "drwxr-xr-x (755)", like ls -l.
    static func describe(mode: UInt32) -> String {
        let type: String
        switch mode & 0o170000 {
        case 0o040000: type = "d"
        case 0o120000: type = "l"
        default: type = "-"
        }
        func triad(_ bits: UInt32, special: Bool, _ letter: String) -> String {
            let execute = bits & 1 != 0
            return (bits & 4 != 0 ? "r" : "-") + (bits & 2 != 0 ? "w" : "-")
                + (special ? (execute ? letter : letter.uppercased()) : (execute ? "x" : "-"))
        }
        let text = type + triad(mode >> 6 & 7, special: mode & 0o4000 != 0, "s")
            + triad(mode >> 3 & 7, special: mode & 0o2000 != 0, "s")
            + triad(mode & 7, special: mode & 0o1000 != 0, "t")
        let octal = mode & 0o7000 != 0 ? String(mode & 0o7777, radix: 8) : String(mode & 0o777, radix: 8)
        return "\(text) (\(octal))"
    }
}

/// Size, contents, dates and permissions of the selection or the current folder.
final class PropertiesWindowController: NSWindowController, NSWindowDelegate {
    private static var open: Set<PropertiesWindowController> = []

    private enum Row: Int, CaseIterable {
        case kind, location, target, size, onDisk, contains, cloud, problems
        case created, modified, permissions, owner, volume

        var title: String {
            switch self {
            case .kind: return "Kind:"
            case .location: return "Location:"
            case .target: return "Points to:"
            case .size: return "Size:"
            case .onDisk: return "On disk:"
            case .contains: return "Contains:"
            case .cloud: return "Cloud:"
            case .problems: return "Not counted:"
            case .created: return "Created:"
            case .modified: return "Modified:"
            case .permissions: return "Permissions:"
            case .owner: return "Owner:"
            case .volume: return "Volume:"
            }
        }
    }

    private let urls: [URL]
    private let insideArchive: Bool
    private let flag = CancelFlag()
    private let grid = NSGridView(numberOfColumns: 2, rows: 0)
    private var values: [Row: NSTextField] = [:]
    private let spinner = NSProgressIndicator()

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        return formatter
    }()

    private static let countFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter
    }()

    /// `items` is the selection; when empty, shows `folder` itself.
    static func open(items: [FileItem], folder: URL, insideArchive: Bool) {
        let controller = PropertiesWindowController(items: items, folder: folder, insideArchive: insideArchive)
        open.insert(controller)
        controller.showWindow(nil)
        controller.start()
    }

    private init(items: [FileItem], folder: URL, insideArchive: Bool) {
        urls = items.isEmpty ? [folder] : items.map(\.url)
        self.insideArchive = insideArchive
        let name: String
        let icon: NSImage
        if items.count > 1 {
            name = "\(items.count) items"
            icon = NSImage(named: NSImage.multipleDocumentsName) ?? NSImage()
        } else if let item = items.first {
            name = item.name
            icon = Icons.icon(for: item)
        } else {
            name = folder.lastPathComponent
            icon = NSWorkspace.shared.icon(for: .folder)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 120),
                              styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "Properties: \(name)"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        build(name: name, icon: icon)

        set(.kind, items.count > 1 ? nil : items.first?.kind ?? "Folder")
        let parent = urls[0].deletingLastPathComponent()
        set(.location, urls[0].path == "/" ? nil : Remote.display(parent.isFileURL ? parent : parent.standardized))
        if items.count == 1, let modified = items[0].modified { set(.modified, Self.dateFormatter.string(from: modified)) }
        window.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func build(name: String, icon: NSImage) {
        guard let content = window?.contentView else { return }
        let image = NSImageView(image: icon)
        image.imageScaling = .scaleProportionallyUpOrDown
        image.widthAnchor.constraint(equalToConstant: 40).isActive = true
        image.heightAnchor.constraint(equalToConstant: 40).isActive = true
        let title = NSTextField(wrappingLabelWithString: name)
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize + 2)
        title.isSelectable = true
        title.preferredMaxLayoutWidth = 330
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let header = NSStackView(views: [image, title, spinner])
        header.alignment = .centerY

        // Padding on each row rather than rowSpacing, which hidden rows would keep.
        grid.rowSpacing = 0
        grid.columnSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        for row in Row.allCases {
            let label = NSTextField(labelWithString: row.title)
            label.textColor = .secondaryLabelColor
            let value = NSTextField(wrappingLabelWithString: "")
            value.isSelectable = true
            value.preferredMaxLayoutWidth = 340
            value.widthAnchor.constraint(equalToConstant: 340).isActive = true
            values[row] = value
            let gridRow = grid.addRow(with: [label, value])
            gridRow.topPadding = 3
            gridRow.bottomPadding = 3
            gridRow.isHidden = true
        }

        let stack = NSStackView(views: [header, grid])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 18, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
    }

    /// Fills in a row, or hides it when there's nothing to say.
    private func set(_ row: Row, _ text: String?) {
        values[row]?.stringValue = text ?? ""
        grid.row(at: row.rawValue).isHidden = text == nil
    }

    private func start() {
        spinner.startAnimation(nil)
        let (urls, flag, insideArchive) = (urls, flag, insideArchive)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let details = urls.count == 1 ? PropertiesDetails.load(urls[0]) : nil
            let volume = Self.describeVolume(urls[0])
            DispatchQueue.main.async {
                self?.show(details)
                self?.set(.volume, volume)
            }
            let totals = PropertiesScan.run(urls, insideArchive: insideArchive, isCancelled: { flag.isCancelled }) { partial in
                DispatchQueue.main.async { self?.show(partial, finished: false) }
            }
            DispatchQueue.main.async { self?.show(totals, finished: true) }
        }
    }

    private func show(_ details: PropertiesDetails?) {
        guard let details else { return }
        set(.target, details.linkTarget)
        set(.created, details.created.map(Self.dateFormatter.string))
        if let modified = details.modified { set(.modified, Self.dateFormatter.string(from: modified)) }
        set(.permissions, details.mode.map(PropertiesDetails.describe))
        set(.owner, details.owner)
    }

    private func show(_ totals: PropertiesTotals, finished: Bool) {
        let suffix = finished ? "" : " so far…"
        set(.size, Self.describe(bytes: totals.bytes, exact: finished) + suffix)
        set(.onDisk, totals.onDisk.map { Self.bytes($0) + suffix })

        let folders = totals.folders - (urls.count == 1 ? totals.rootFolders : 0)
        let isFolder = urls.count > 1 || totals.rootFolders > 0
        set(.contains, isFolder ? "\(Self.count(totals.files, "file")), \(Self.count(folders, "folder"))" : nil)

        var cloud: [String] = []
        if totals.cloudFiles > 0 {
            cloud.append("\(Self.count(totals.cloudFiles, "file")) not downloaded (included in Size, not in On disk)")
        }
        if totals.cloudFolders > 0 {
            cloud.append("\(Self.count(totals.cloudFolders, "folder")) not downloaded; their contents can't be counted until they are")
        }
        set(.cloud, cloud.isEmpty ? nil : cloud.joined(separator: "\n"))

        var problems: [String] = []
        if totals.unreadable > 0 {
            problems.append("\(Self.count(totals.unreadable, "item")) couldn't be read"
                            + (totals.firstError.map { " (\($0))" } ?? ""))
        }
        if totals.otherVolumes > 0 { problems.append("\(Self.count(totals.otherVolumes, "folder")) on other volumes") }
        set(.problems, problems.isEmpty ? nil : problems.joined(separator: "\n"))

        if finished { spinner.stopAnimation(nil) }
    }

    private static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private static func describe(bytes value: Int64, exact: Bool) -> String {
        guard exact, value >= 1000 else { return bytes(value) }
        return "\(bytes(value)) (\(countFormatter.string(from: NSNumber(value: value)) ?? String(value)) bytes)"
    }

    private static func count(_ value: Int, _ noun: String) -> String {
        "\(countFormatter.string(from: NSNumber(value: value)) ?? String(value)) \(noun)\(value == 1 ? "" : "s")"
    }

    private static func describeVolume(_ url: URL) -> String? {
        guard url.isFileURL else { return nil }
        // Inside an archive the URL isn't a real path; ask about the archive.
        let real = ArchiveSupport.split(url)?.archive ?? url
        let keys: Set<URLResourceKey> = [.volumeLocalizedNameKey, .volumeTotalCapacityKey,
                                         .volumeAvailableCapacityForImportantUsageKey]
        guard let values = try? real.resourceValues(forKeys: keys), let name = values.volumeLocalizedName else { return nil }
        guard let total = values.volumeTotalCapacity, let free = values.volumeAvailableCapacityForImportantUsage else { return name }
        return "\(name): \(bytes(free)) free of \(bytes(Int64(total)))"
    }

    func windowWillClose(_ notification: Notification) {
        flag.cancel()
        Self.open.remove(self)
    }
}
