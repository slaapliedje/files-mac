import CArchive
import CryptoKit
import Foundation

/// Archives browsed as folders. A path that runs through an archive file, like
/// /Users/me/src.tar.gz/src/lib, is a "virtual" path: the part after the
/// archive is a directory inside it. Archives are read-only.
enum ArchiveSupport {
    static let suffixes = [
        ".zip", ".jar", ".cbz", ".tar", ".tgz", ".tar.gz", ".tbz", ".tbz2", ".tar.bz2", ".txz", ".tar.xz",
        ".tzst", ".tar.zst", ".tar.lz", ".tar.lzma", ".7z", ".rar", ".cbr", ".iso", ".cpio", ".xar", ".pkg",
        ".lha", ".lzh", ".cab", ".a", ".deb", ".rpm",
    ]

    static func isArchive(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return suffixes.contains { name.hasSuffix($0) && name.count > $0.count }
    }

    /// Splits a path that runs through an archive into the archive file and
    /// the directory inside it ("" for the archive's root). Nil for real paths.
    static func split(_ url: URL) -> (archive: URL, inner: String)? {
        guard url.isFileURL else { return nil }
        let components = url.standardizedFileURL.pathComponents
        var path = "/"
        for (index, component) in components.enumerated().dropFirst() {
            path = (path as NSString).appendingPathComponent(component)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return nil }
            if !isDirectory.boolValue {
                let archive = URL(fileURLWithPath: path)
                guard isArchive(archive) else { return nil }
                return (archive, components[(index + 1)...].joined(separator: "/"))
            }
        }
        return nil
    }

    /// Normalizes an entry path and rejects anything that could escape the
    /// extraction folder ("..", absolute paths).
    static func sanitize(_ raw: String) -> String? {
        var parts: [Substring] = []
        for part in raw.split(separator: "/", omittingEmptySubsequences: true) where part != "." {
            if part == ".." { return nil }
            parts.append(part)
        }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }

    fileprivate static func error(_ archive: OpaquePointer?, _ fallback: String) -> NSError {
        let message = archive.flatMap { archive_error_string($0) }.map { String(cString: $0) } ?? fallback
        return NSError(domain: "org.mmga.files.archive", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    fileprivate static func open(_ archive: URL) throws -> OpaquePointer {
        guard let reader = archive_read_new() else { throw error(nil, "Couldn't create an archive reader") }
        archive_read_support_filter_all(reader)
        archive_read_support_format_all(reader)
        guard archive_read_open_filename(reader, archive.path, 1 << 16) == ARCHIVE_OK else {
            let failure = error(reader, "Couldn't open \(archive.lastPathComponent)")
            archive_read_free(reader)
            throw failure
        }
        return reader
    }

    fileprivate static func entryPath(_ entry: OpaquePointer) -> String? {
        let raw = archive_entry_pathname_utf8(entry) ?? archive_entry_pathname(entry)
        return raw.flatMap { sanitize(String(cString: $0)) }
    }
}

/// The table of contents of one archive, built by reading every header once.
final class ArchiveIndex {
    struct Entry {
        let path: String
        let isDirectory: Bool
        let isSymlink: Bool
        let size: Int64
        let modified: Date?
        var name: String { (path as NSString).lastPathComponent }
    }

    private(set) var children: [String: [Entry]] = [:]

    private static let lock = NSLock()
    private static var cache: [String: (stamp: Date?, size: Int, index: ArchiveIndex)] = [:]

    /// Cached per archive until the file's size or modification date changes.
    static func load(_ archive: URL) throws -> ArchiveIndex {
        let values = try? archive.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let stamp = values?.contentModificationDate
        let size = values?.fileSize ?? -1
        if let cached = lock.withLock({ cache[archive.path] }), cached.stamp == stamp, cached.size == size {
            return cached.index
        }
        let index = try ArchiveIndex(archive)
        lock.withLock { cache[archive.path] = (stamp, size, index) }
        return index
    }

    private init(_ archive: URL) throws {
        let reader = try ArchiveSupport.open(archive)
        defer { archive_read_free(reader) }
        var byDirectory: [String: [String: Entry]] = ["": [:]]

        func add(_ entry: Entry) {
            let parent = (entry.path as NSString).deletingLastPathComponent
            ensureDirectory(parent)
            // Real entries win over implied directories; later duplicates win (tar appends).
            if entry.isDirectory, byDirectory[parent]?[entry.name] != nil { return }
            byDirectory[parent, default: [:]][entry.name] = entry
            if entry.isDirectory { byDirectory[entry.path, default: [:]] = byDirectory[entry.path] ?? [:] }
        }
        func ensureDirectory(_ path: String) {
            guard !path.isEmpty, byDirectory[path] == nil else { return }
            byDirectory[path] = [:]
            let parent = (path as NSString).deletingLastPathComponent
            ensureDirectory(parent)
            byDirectory[parent, default: [:]][(path as NSString).lastPathComponent] =
                Entry(path: path, isDirectory: true, isSymlink: false, size: 0, modified: nil)
        }

        var entry: OpaquePointer?
        while true {
            let status = archive_read_next_header(reader, &entry)
            if status == ARCHIVE_EOF { break }
            guard status >= ARCHIVE_WARN, let entry else { throw ArchiveSupport.error(reader, "Corrupt archive") }
            defer { archive_read_data_skip(reader) }
            guard let path = ArchiveSupport.entryPath(entry) else { continue }
            let type = Int32(archive_entry_filetype(entry)) & AE_IFMT
            let mtime = archive_entry_mtime(entry)
            add(Entry(path: path, isDirectory: type == AE_IFDIR, isSymlink: type == AE_IFLNK,
                      size: archive_entry_size(entry),
                      modified: mtime > 0 ? Date(timeIntervalSince1970: TimeInterval(mtime)) : nil))
        }
        children = byDirectory.mapValues { Array($0.values) }
    }

    func entry(at path: String) -> Entry? {
        let parent = (path as NSString).deletingLastPathComponent
        return children[parent]?.first { $0.path == path }
    }

    func isDirectory(_ path: String) -> Bool { path.isEmpty || children[path] != nil }

    /// Total size of a file, or of everything under a directory.
    func size(of path: String) -> Int64 {
        guard isDirectory(path) else { return entry(at: path)?.size ?? 0 }
        return (children[path] ?? []).reduce(0) { $0 + ($1.isDirectory ? size(of: $1.path) : $1.size) }
    }
}

enum ArchiveExtractor {
    /// Extracts entries (files, or directories recursively) to their targets.
    /// `progress` gets the bytes written so far and returns false to cancel.
    /// Returns per-entry problems; throws if the archive can't be read at all.
    static func extract(_ archive: URL, items: [(inner: String, target: URL)],
                        progress: (Int64) -> Bool) throws -> [String] {
        let reader = try ArchiveSupport.open(archive)
        defer { archive_read_free(reader) }
        let fileManager = FileManager.default
        var problems: [String] = []
        var written: Int64 = 0
        var extracted: [String: URL] = [:]
        var buffer = [UInt8](repeating: 0, count: 1 << 16)

        var entry: OpaquePointer?
        while true {
            let status = archive_read_next_header(reader, &entry)
            if status == ARCHIVE_EOF { break }
            guard status >= ARCHIVE_WARN, let entry else { throw ArchiveSupport.error(reader, "Corrupt archive") }
            guard let path = ArchiveSupport.entryPath(entry),
                  let item = items.first(where: { path == $0.inner || path.hasPrefix($0.inner + "/") }) else {
                archive_read_data_skip(reader)
                continue
            }
            let remainder = path == item.inner ? "" : String(path.dropFirst(item.inner.count + 1))
            let target = remainder.isEmpty ? item.target : item.target.appendingPathComponent(remainder)
            let name = (path as NSString).lastPathComponent

            if archive_entry_is_encrypted(entry) != 0 {
                problems.append("\(name): encrypted entries aren't supported yet")
                archive_read_data_skip(reader)
                continue
            }
            do {
                try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                // A symlink extracted earlier must not redirect writes outside the target folder.
                guard isInside(target.deletingLastPathComponent(), item.target.deletingLastPathComponent()) else {
                    problems.append("\(name): skipped, it would be written outside the destination")
                    archive_read_data_skip(reader)
                    continue
                }
                let type = Int32(archive_entry_filetype(entry)) & AE_IFMT
                if let hardlink = archive_entry_hardlink(entry).flatMap({ ArchiveSupport.sanitize(String(cString: $0)) }) {
                    guard let original = extracted[hardlink] else { throw CocoaError(.fileNoSuchFile) }
                    try fileManager.linkItem(at: original, to: target)
                } else if type == AE_IFDIR {
                    try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
                } else if type == AE_IFLNK {
                    let destination = archive_entry_symlink(entry).map { String(cString: $0) } ?? ""
                    try fileManager.createSymbolicLink(atPath: target.path, withDestinationPath: destination)
                } else if type == AE_IFREG {
                    guard fileManager.createFile(atPath: target.path, contents: nil) else {
                        throw CocoaError(.fileWriteNoPermission)
                    }
                    let handle = try FileHandle(forWritingTo: target)
                    defer { try? handle.close() }
                    while true {
                        let count = archive_read_data(reader, &buffer, buffer.count)
                        if count == 0 { break }
                        guard count > 0 else { throw ArchiveSupport.error(reader, "Read error") }
                        try handle.write(contentsOf: buffer[0..<count])
                        written += Int64(count)
                        if !progress(written) {
                            try? fileManager.removeItem(at: target)
                            throw CocoaError(.userCancelled)
                        }
                    }
                } else {
                    problems.append("\(name): skipped special file")
                    archive_read_data_skip(reader)
                    continue
                }
                extracted[path] = target
                if type != AE_IFLNK {
                    var attributes: [FileAttributeKey: Any] = [:]
                    let mtime = archive_entry_mtime(entry)
                    if mtime > 0 { attributes[.modificationDate] = Date(timeIntervalSince1970: TimeInterval(mtime)) }
                    let permissions = Int(archive_entry_perm(entry)) & 0o777
                    if permissions != 0 { attributes[.posixPermissions] = permissions | (type == AE_IFDIR ? 0o700 : 0o600) }
                    try? fileManager.setAttributes(attributes, ofItemAtPath: target.path)
                }
            } catch let error as CocoaError where error.code == .userCancelled {
                throw error
            } catch {
                problems.append("\(name): \(error.localizedDescription)")
            }
        }
        return problems
    }

    private static func isInside(_ path: URL, _ root: URL) -> Bool {
        let real = TerminalPane.realPath(path.path)
        let base = TerminalPane.realPath(root.path)
        return real == base || real.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }
}

/// Extracts archive entries on demand so they can be opened, previewed,
/// dragged or handed to commands. Cleared at launch.
enum ArchiveCache {
    static let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("org.mmga.Files/archives")

    static func clear() {
        try? FileManager.default.removeItem(at: root)
    }

    private static func directory(for archive: URL) -> URL {
        let stamp = (try? archive.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let key = "\(archive.path)|\(stamp?.timeIntervalSince1970 ?? 0)"
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(digest)
    }

    /// Real files for virtual URLs, in the same order. Real URLs pass through.
    static func materialize(_ urls: [URL]) throws -> [URL] {
        var result = urls
        var pending: [URL: [(index: Int, inner: String, target: URL)]] = [:]
        for (index, url) in urls.enumerated() {
            guard let (archive, inner) = ArchiveSupport.split(url), !inner.isEmpty else { continue }
            let target = directory(for: archive).appendingPathComponent(inner)
            result[index] = target
            if !FileManager.default.fileExists(atPath: target.path) {
                pending[archive, default: []].append((index, inner, target))
            }
        }
        for (archive, items) in pending {
            let problems = try ArchiveExtractor.extract(archive, items: items.map { ($0.inner, $0.target) }) { _ in true }
            if let first = problems.first, items.contains(where: { !FileManager.default.fileExists(atPath: $0.target.path) }) {
                throw NSError(domain: "org.mmga.files.archive", code: 2, userInfo: [NSLocalizedDescriptionKey: first])
            }
        }
        return result
    }
}
