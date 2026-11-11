import AppKit
import UniformTypeIdentifiers

struct FileItem {
    let url: URL
    let name: String
    /// True for real folders and symlinks to folders; false for packages like .app.
    let isDirectory: Bool
    let isPackage: Bool
    let isSymlink: Bool
    let size: Int64?
    let modified: Date?
    let type: UTType?
    /// Set in cloud folders (Synology Drive, iCloud Drive, …).
    let cloud: CloudState?

    static let keys: [URLResourceKey] = [
        .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey,
        .fileSizeKey, .contentModificationDateKey, .contentTypeKey,
    ]

    init?(_ url: URL) {
        let inCloud = CloudState.applies(to: url)
        guard var values = try? url.resourceValues(forKeys: Set(Self.keys + (inCloud ? CloudState.keys : []))) else { return nil }
        cloud = inCloud ? CloudState(values) : nil
        self.url = url
        name = url.lastPathComponent
        isSymlink = values.isSymbolicLink ?? false
        if isSymlink, let target = try? url.resolvingSymlinksInPath().resourceValues(forKeys: Set(Self.keys)) {
            values = target
        }
        isPackage = values.isPackage ?? false
        isDirectory = (values.isDirectory ?? false) && !isPackage
        size = isDirectory ? nil : values.fileSize.map(Int64.init)
        modified = values.contentModificationDate
        type = values.contentType
    }

    /// An entry inside an archive; `url` is its virtual path.
    init(archiveEntry entry: ArchiveIndex.Entry, in directory: URL) {
        url = directory.appendingPathComponent(entry.name)
        name = entry.name
        isDirectory = entry.isDirectory
        isPackage = false
        isSymlink = entry.isSymlink
        size = entry.isDirectory ? nil : entry.size
        modified = entry.modified
        type = entry.isDirectory ? .folder : UTType(filenameExtension: url.pathExtension)
        cloud = nil
    }

    /// A file on an SFTP server; `target` is what a symlink points at.
    init(remoteName name: String, attributes: SFTPAttributes, target: SFTPAttributes?, in directory: URL) {
        url = directory.appendingPathComponent(name)
        self.name = name
        isSymlink = attributes.isSymlink
        let resolved = target ?? attributes
        isDirectory = resolved.isDirectory
        isPackage = false
        size = isDirectory ? nil : resolved.size.map(Int64.init)
        modified = resolved.modified
        type = isDirectory ? .folder : UTType(filenameExtension: url.pathExtension)
        cloud = nil
    }

    static func load(_ directory: URL, showHidden: Bool) throws -> [FileItem] {
        if let (host, path) = Remote.split(directory) {
            let connection = try SFTPPool.shared.connection(for: host)
            return try connection.list(path)
                .filter { showHidden || !$0.name.hasPrefix(".") }
                .map { entry in
                    let target = entry.attributes.isSymlink ? try? connection.stat(connection.join(path, entry.name)) : nil
                    return FileItem(remoteName: entry.name, attributes: entry.attributes, target: target, in: directory)
                }
        }
        if let (archive, inner) = ArchiveSupport.split(directory) {
            let index = try ArchiveIndex.load(archive)
            guard let entries = index.children[inner] else { throw CocoaError(.fileNoSuchFile) }
            return entries
                .filter { showHidden || !$0.name.hasPrefix(".") }
                .map { FileItem(archiveEntry: $0, in: directory) }
        }
        return try FileManager.default
            .contentsOfDirectory(at: directory, includingPropertiesForKeys: keys + (CloudState.applies(to: directory) ? CloudState.keys : []),
                                 options: showHidden ? [] : [.skipsHiddenFiles])
            .compactMap(FileItem.init)
    }

    private static var kindCache: [String: String] = [:]

    /// Localized kind, cached per type because the lookup is slow on huge folders.
    var kind: String {
        if isSymlink && isDirectory { return "Folder (link)" }
        if isDirectory { return "Folder" }
        guard let type else { return "Document" }
        if let cached = Self.kindCache[type.identifier] { return cached }
        let kind = type.localizedDescription ?? type.identifier
        Self.kindCache[type.identifier] = kind
        return kind
    }

    static func sorted(_ items: [FileItem], key: String, ascending: Bool, foldersFirst: Bool) -> [FileItem] {
        items.sorted { a, b in
            if foldersFirst, a.isDirectory != b.isDirectory { return a.isDirectory }
            let order: ComparisonResult
            switch key {
            case "size": order = compare(a.size ?? -1, b.size ?? -1)
            case "date": order = compare(a.modified ?? .distantPast, b.modified ?? .distantPast)
            case "kind": order = a.kind.localizedStandardCompare(b.kind)
            default: order = .orderedSame
            }
            let result = order == .orderedSame ? a.name.localizedStandardCompare(b.name) : order
            return ascending ? result == .orderedAscending : result == .orderedDescending
        }
    }

    private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
    }
}

enum Icons {
    private static var cache: [String: NSImage] = [:]

    /// Icons are looked up per type, not per file, which keeps big folders fast.
    /// Apps are the exception since each has its own icon.
    static func icon(for item: FileItem) -> NSImage {
        let key = item.isPackage ? item.url.path
            : item.isDirectory ? UTType.folder.identifier
            : (item.type ?? .data).identifier
        if let image = cache[key] { return image }
        let image = item.isPackage ? NSWorkspace.shared.icon(forFile: item.url.path)
            : NSWorkspace.shared.icon(for: item.isDirectory ? .folder : (item.type ?? .data))
        cache[key] = image
        return image
    }
}

/// Fires when entries are added, removed or renamed in a directory.
final class DirectoryWatcher {
    private var source: DispatchSourceFileSystemObject?
    var onChange: () -> Void = {}

    func watch(_ url: URL) {
        stop()
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename, .link, .attrib], queue: .main)
        source.setEventHandler { [weak self] in self?.onChange() }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
    }

    func stop() {
        source?.cancel()
        source = nil
    }
}
