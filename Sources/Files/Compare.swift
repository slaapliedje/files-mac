import Foundation

/// Folder comparison: the quick side-by-side Compare and the recursive sync planner.
enum FolderCompare {
    /// How an item compares with its namesake in the other folder.
    enum State { case onlyHere, newer, older, differs, same }

    /// Dates closer than this count as equal (FAT and SMB round to 2 s).
    static let tolerance: TimeInterval = 2

    struct Entry {
        let name: String
        /// Real folders only; symlinks are compared as files and never followed.
        let isDirectory: Bool
        let size: Int64
        let modified: Date
    }

    private static let keys: [URLResourceKey] = [
        .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
    ]

    static func entries(in directory: URL, includeHidden: Bool) throws -> [Entry] {
        try FileManager.default
            .contentsOfDirectory(at: directory, includingPropertiesForKeys: keys,
                                 options: includeHidden ? [] : [.skipsHiddenFiles])
            .compactMap { url in
                guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
                let isLink = values.isSymbolicLink ?? false
                return Entry(name: url.lastPathComponent,
                             isDirectory: !isLink && (values.isDirectory ?? false),
                             size: Int64(values.fileSize ?? 0),
                             modified: values.contentModificationDate ?? .distantPast)
            }
    }

    /// Compares two files by size and date, plus bytes when `contents` is set.
    /// The result is from `a`'s point of view.
    static func compareFiles(_ a: Entry, _ b: Entry, aURL: URL? = nil, bURL: URL? = nil,
                             contents: Bool = false) -> State {
        let delta = a.modified.timeIntervalSince(b.modified)
        if a.size == b.size {
            if contents, let aURL, let bURL {
                if sameContents(aURL, bURL) { return .same }
            } else if abs(delta) <= tolerance {
                return .same
            }
        }
        if abs(delta) <= tolerance { return .differs }
        return delta > 0 ? .newer : .older
    }

    static func sameContents(_ a: URL, _ b: URL) -> Bool {
        guard let fa = FileHandle(forReadingAtPath: a.path),
              let fb = FileHandle(forReadingAtPath: b.path) else { return false }
        defer { try? fa.close(); try? fb.close() }
        while true {
            let da = (try? fa.read(upToCount: 1 << 20)) ?? Data()
            let db = (try? fb.read(upToCount: 1 << 20)) ?? Data()
            if da != db { return false }
            if da.isEmpty { return true }
        }
    }

    /// True if anything below the two folders differs. Stops at the first difference.
    static func foldersDiffer(_ a: URL, _ b: URL, includeHidden: Bool, excludes: [String] = [],
                              isCancelled: () -> Bool = { false }) -> Bool {
        guard !isCancelled(),
              let left = try? entries(in: a, includeHidden: includeHidden),
              let right = try? entries(in: b, includeHidden: includeHidden) else { return true }
        let l = Dictionary(left.filter { !excluded($0.name, excludes) }.map { ($0.name, $0) }) { x, _ in x }
        let r = Dictionary(right.filter { !excluded($0.name, excludes) }.map { ($0.name, $0) }) { x, _ in x }
        guard Set(l.keys) == Set(r.keys) else { return true }
        for (name, x) in l {
            let y = r[name]!
            if x.isDirectory != y.isDirectory { return true }
            if x.isDirectory {
                if foldersDiffer(a.appendingPathComponent(name), b.appendingPathComponent(name),
                                 includeHidden: includeHidden, excludes: excludes, isCancelled: isCancelled) {
                    return true
                }
            } else if compareFiles(x, y) != .same {
                return true
            }
        }
        return false
    }

    static func excluded(_ name: String, _ globs: [String]) -> Bool {
        globs.contains { fnmatch($0, name, 0) == 0 }
    }

    /// Marks for both listers. Folders on both sides are compared deeply when
    /// `deep` (both are real folders, not archives); otherwise they are left unmarked.
    static func compareListings(_ left: [FileItem], _ right: [FileItem], deep: Bool,
                                includeHidden: Bool) -> (left: [String: State], right: [String: State]) {
        let r = Dictionary(right.map { ($0.name, $0) }) { x, _ in x }
        var leftMarks: [String: State] = [:]
        var rightMarks: [String: State] = [:]
        for x in left {
            guard let y = r[x.name] else {
                leftMarks[x.name] = .onlyHere
                continue
            }
            let state: State?
            if x.isDirectory != y.isDirectory {
                state = .differs
            } else if x.isDirectory {
                if deep {
                    state = foldersDiffer(x.url, y.url, includeHidden: includeHidden) ? .differs : .same
                } else {
                    state = nil
                }
            } else {
                state = compareFiles(entry(x), entry(y))
            }
            guard let state else { continue }
            leftMarks[x.name] = state
            rightMarks[x.name] = state == .newer ? .older : state == .older ? .newer : state
        }
        let names = Set(left.map(\.name))
        for y in right where !names.contains(y.name) { rightMarks[y.name] = .onlyHere }
        return (leftMarks, rightMarks)
    }

    private static func entry(_ item: FileItem) -> Entry {
        Entry(name: item.name, isDirectory: item.isDirectory,
              size: item.size ?? 0, modified: item.modified ?? .distantPast)
    }
}

/// What a sync would do, item by item. Built off the main thread, edited in
/// the Sync window, then run by `FileOperations`.
struct SyncPlan {
    enum Mode: Int, CaseIterable {
        /// Copy new and newer items to the right; never delete.
        case update
        /// Make the right identical to the left; extra items are trashed.
        case mirror
        /// Copy new items both ways; the newer copy wins.
        case twoWay

        var title: String {
            switch self {
            case .update: return "Update DEST"
            case .mirror: return "Mirror to DEST"
            case .twoWay: return "Two-way"
            }
        }
    }

    enum Action { case copyRight, copyLeft, trashRight, skip }

    struct Item {
        /// Relative to both roots, "/"-separated.
        let path: String
        let left: FolderCompare.Entry?
        let right: FolderCompare.Entry?
        let reason: String
        /// What the plan suggests; `action` is what the user picked.
        let suggested: Action
        var action: Action
        /// Needs a human: same date but different contents, or a file/folder clash.
        let conflict: Bool
    }

    struct Options {
        var mode: Mode = .update
        var contents = false
        var includeHidden = true
        var excludes: [String] = [".DS_Store"]
    }

    static func build(left: URL, right: URL, options: Options,
                      isCancelled: () -> Bool = { false }, progress: (String) -> Void = { _ in }) throws -> [Item] {
        var items: [Item] = []
        try scan("", left, right, options, &items, isCancelled, progress)
        return items
    }

    private static func scan(_ relative: String, _ left: URL, _ right: URL, _ options: Options,
                             _ items: inout [Item], _ isCancelled: () -> Bool,
                             _ progress: (String) -> Void) throws {
        if isCancelled() { throw CocoaError(.userCancelled) }
        progress(relative)
        let a = left.appendingPathComponent(relative)
        let b = right.appendingPathComponent(relative)
        func list(_ url: URL) throws -> [String: FolderCompare.Entry] {
            let entries = try FolderCompare.entries(in: url, includeHidden: options.includeHidden)
                .filter { !FolderCompare.excluded($0.name, options.excludes) }
            return Dictionary(entries.map { ($0.name, $0) }) { x, _ in x }
        }
        let l = try list(a)
        let r = try list(b)
        let mode = options.mode

        for name in Set(l.keys).union(r.keys).sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            let path = relative.isEmpty ? name : relative + "/" + name
            func add(_ reason: String, _ action: Action, conflict: Bool = false) {
                items.append(Item(path: path, left: l[name], right: r[name], reason: reason,
                                  suggested: action, action: action, conflict: conflict))
            }
            switch (l[name], r[name]) {
            case let (x?, nil):
                add(x.isDirectory ? "new folder" : "new", .copyRight)
            case let (nil, y?):
                switch mode {
                case .update: continue
                case .mirror: add("not in SOURCE", .trashRight)
                case .twoWay: add(y.isDirectory ? "new folder" : "new", .copyLeft)
                }
            case (nil, nil):
                continue
            case let (x?, y?):
                if x.isDirectory && y.isDirectory {
                    try scan(path, left, right, options, &items, isCancelled, progress)
                    continue
                }
                if x.isDirectory != y.isDirectory {
                    add(x.isDirectory ? "folder vs file" : "file vs folder",
                        mode == .mirror ? .copyRight : .skip, conflict: true)
                    continue
                }
                let state = FolderCompare.compareFiles(x, y, aURL: a.appendingPathComponent(name),
                                                       bURL: b.appendingPathComponent(name),
                                                       contents: options.contents)
                switch (state, mode) {
                case (.same, _), (.onlyHere, _):
                    continue
                case (.newer, _):
                    add("newer", .copyRight)
                case (.older, .update):
                    add("DEST is newer", .skip)
                case (.older, .mirror):
                    add("DEST is newer", .copyRight)
                case (.older, .twoWay):
                    add("DEST is newer", .copyLeft)
                case (.differs, .mirror):
                    add("different, same date", .copyRight)
                case (.differs, _):
                    add("different, same date", .skip, conflict: true)
                }
            }
        }
    }
}
