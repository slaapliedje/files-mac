import AppKit

/// Runs copy/move/delete jobs one at a time on a background queue, with
/// progress, cancellation and conflict prompts.
final class FileOperations {
    static let shared = FileOperations()
    static let didFinish = Notification.Name("org.mmga.files.operationFinished")

    /// `extract` copies entries out of an archive (sources are virtual paths).
    enum Kind { case copy, move, trash, delete, extract }

    struct Status {
        var title: String
        var fraction: Double?
        var queued: Int
    }

    /// Status observers run on the main thread; nil means idle.
    private var observers: [(Status?) -> Void] = []

    func addStatusObserver(_ observer: @escaping (Status?) -> Void) {
        observers.append(observer)
    }

    private func notify(_ status: Status?) {
        observers.forEach { $0(status) }
    }

    private let queue = DispatchQueue(label: "org.mmga.files.operations")
    private let lock = NSLock()
    private var _cancelled = false
    private var queued = 0

    var cancelled: Bool {
        get { lock.withLock { _cancelled } }
        set { lock.withLock { _cancelled = newValue } }
    }

    // Byte accounting for the job in progress (operations queue only).
    var totalBytes: Int64 = 0
    var finishedBytes: Int64 = 0
    var innerFinished: Int64 = 0
    var currentFileCopied: Int64 = 0
    var currentTitle = ""
    private var lastReport = Date.distantPast
    private var copyErrors: [String] = []

    /// `name` renames the item on the way when there's a single source.
    func enqueue(_ kind: Kind, _ sources: [URL], to destination: URL? = nil, as name: String? = nil) {
        guard !sources.isEmpty else { return }
        schedule { [self] in run(kind, sources, destination, name) }
    }

    /// One step of a sync: copy over whatever is at the target, or trash.
    enum SyncStep {
        case copy(URL, to: URL)
        case trash(URL)
    }

    func enqueueSync(_ steps: [SyncStep]) {
        guard !steps.isEmpty else { return }
        schedule { [self] in runSync(steps) }
    }

    func schedule(_ job: @escaping () -> Void) {
        queued += 1
        queue.async { [self] in
            cancelled = false
            job()
            DispatchQueue.main.async { [self] in
                queued -= 1
                if queued == 0 { notify(nil) }
                NotificationCenter.default.post(name: Self.didFinish, object: nil)
            }
        }
    }

    func cancel() { cancelled = true }

    // MARK: - Running

    private func run(_ kind: Kind, _ sources: [URL], _ destination: URL?, _ name: String?) {
        if kind != .extract, sources.contains(where: Remote.isRemote) || destination.map(Remote.isRemote) == true {
            return runRemote(kind, sources, destination, name)
        }
        var errors: [String] = []
        let verb: String
        switch kind {
        case .copy: verb = "Copying"
        case .move: verb = "Moving"
        case .trash: verb = "Trashing"
        case .delete: verb = "Deleting"
        case .extract: verb = "Extracting"
        }

        switch kind {
        case .trash, .delete:
            var untrashable: [URL] = []
            defer { if !untrashable.isEmpty { offerDelete(untrashable) } }
            for (index, url) in sources.enumerated() where !cancelled {
                report("\(verb) \(url.lastPathComponent)", Double(index) / Double(sources.count), force: true)
                do {
                    if kind == .trash {
                        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    } else {
                        try FileManager.default.removeItem(at: url)
                    }
                } catch where kind == .trash && Self.isNetworkVolume(url) {
                    untrashable.append(url)
                } catch {
                    errors.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            }

        case .copy, .move:
            guard let destination else { return }
            report("Preparing…", nil, force: true)
            let sizes = sources.map(Self.totalSize)
            totalBytes = sizes.reduce(0, +)
            finishedBytes = 0
            var policy: ConflictChoice?

            for (index, source) in sources.enumerated() {
                if cancelled { break }
                defer { finishedBytes += sizes[index] }
                currentTitle = "\(verb) \(source.lastPathComponent) (\(index + 1) of \(sources.count))"
                report(currentTitle, fraction, force: true)

                var target = destination.appendingPathComponent(sources.count == 1 ? name ?? source.lastPathComponent : source.lastPathComponent)
                if target.standardizedFileURL == source.standardizedFileURL {
                    if kind == .move { continue }
                    target = Self.uniqueURL(for: target, suffix: "copy")
                } else if destination.standardizedFileURL.path.hasPrefix(source.standardizedFileURL.path + "/") {
                    errors.append("\(source.lastPathComponent): can't \(kind == .move ? "move" : "copy") a folder into itself")
                    continue
                } else {
                    guard let resolved = resolveConflict(target, policy: &policy, errors: &errors) else { continue }
                    target = resolved
                }

                do {
                    if kind == .move {
                        if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 { continue }
                        guard errno == EXDEV else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    }
                    copyErrors = []
                    try copy(source, to: target)
                    errors += copyErrors
                    if kind == .move && copyErrors.isEmpty {
                        try FileManager.default.removeItem(at: source)
                    }
                } catch {
                    if cancelled { try? FileManager.default.removeItem(at: target) }
                    if !cancelled || (error as? POSIXError)?.code != .ECANCELED {
                        errors.append("\(source.lastPathComponent): \(error.localizedDescription)")
                    }
                }
            }

        case .extract:
            guard let destination, let (archive, _) = ArchiveSupport.split(sources[0]) else { return }
            report("Reading \(archive.lastPathComponent)…", nil, force: true)
            do {
                let index = try ArchiveIndex.load(archive)
                var items: [(inner: String, target: URL)] = []
                var policy: ConflictChoice?
                for source in sources where !cancelled {
                    guard let (_, inner) = ArchiveSupport.split(source), !inner.isEmpty else { continue }
                    let targetName = sources.count == 1 ? name ?? source.lastPathComponent : source.lastPathComponent
                    guard let target = resolveConflict(destination.appendingPathComponent(targetName),
                                                       policy: &policy, errors: &errors) else { continue }
                    items.append((inner, target))
                }
                guard !cancelled, !items.isEmpty else { break }
                totalBytes = items.reduce(0) { $0 + index.size(of: $1.inner) }
                finishedBytes = 0
                innerFinished = 0
                currentFileCopied = 0
                currentTitle = "Extracting \(items.count == 1 ? items[0].target.lastPathComponent : "\(items.count) items") from \(archive.lastPathComponent)"
                errors += try ArchiveExtractor.extract(archive, items: items) { bytes in
                    currentFileCopied = bytes
                    report(currentTitle, fraction)
                    return !cancelled
                }
            } catch let error as CocoaError where error.code == .userCancelled {
                // Cancelled; the partial file is already gone.
            } catch {
                errors.append("\(archive.lastPathComponent): \(error.localizedDescription)")
            }
        }

        showErrors(errors)
    }

    private func runSync(_ steps: [SyncStep]) {
        var errors: [String] = []
        report("Preparing…", nil, force: true)
        let sizes = steps.map { step -> Int64 in
            if case .copy(let source, _) = step { return Self.totalSize(source) }
            return 0
        }
        totalBytes = sizes.reduce(0, +)
        finishedBytes = 0

        for (index, step) in steps.enumerated() where !cancelled {
            defer { finishedBytes += sizes[index] }
            switch step {
            case .trash(let url):
                report("Trashing \(url.lastPathComponent)", fraction, force: true)
                do {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                } catch {
                    errors.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }

            case .copy(let source, let target):
                currentTitle = "Syncing \(source.lastPathComponent) (\(index + 1) of \(steps.count))"
                report(currentTitle, fraction, force: true)
                // Copy next to the target, then rename over it, so an interrupted
                // sync never leaves a half-written file in place of a good one.
                let temp = target.deletingLastPathComponent()
                    .appendingPathComponent(".\(target.lastPathComponent).files-sync-\(UUID().uuidString.prefix(8))")
                do {
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                            withIntermediateDirectories: true)
                    copyErrors = []
                    try copy(source, to: temp)
                    guard copyErrors.isEmpty else {
                        errors += copyErrors
                        try? FileManager.default.removeItem(at: temp)
                        continue
                    }
                    // Folders can't be renamed over; the old item goes to the Trash.
                    if Self.isDirectory(target) || (Self.exists(target) && Self.isDirectory(temp)) {
                        try FileManager.default.trashItem(at: target, resultingItemURL: nil)
                    }
                    if rename(temp.path, target.path) != 0 {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                } catch {
                    try? FileManager.default.removeItem(at: temp)
                    if !cancelled || (error as? POSIXError)?.code != .ECANCELED {
                        errors.append("\(source.lastPathComponent): \(error.localizedDescription)")
                    }
                }
            }
        }
        showErrors(errors)
    }

    static func isNetworkVolume(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false
    }

    /// Network shares have no Trash: offer to delete instead.
    private func offerDelete(_ urls: [URL]) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = urls.count == 1
                ? "“\(urls[0].lastPathComponent)” can't be moved to the Trash. Delete it permanently?"
                : "\(urls.count) items can't be moved to the Trash. Delete them permanently?"
            alert.informativeText = Volumes.recycleBin(containing: urls[0]) != nil
                ? "This share has a #recycle folder, so if the Synology recycle bin is on, a copy is kept there."
                : "This share has no Trash, so this can't be undone."
            alert.addButton(withTitle: "Delete")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { self.enqueue(.delete, urls) }
        }
    }

    func showErrors(_ errors: [String]) {
        guard !errors.isEmpty else { return }
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "Some items couldn't be processed"
            alert.informativeText = errors.prefix(20).joined(separator: "\n")
                + (errors.count > 20 ? "\n…and \(errors.count - 20) more" : "")
            alert.runModal()
        }
    }

    var fraction: Double? {
        guard totalBytes > 0 else { return nil }
        return min(1, Double(finishedBytes + innerFinished + currentFileCopied) / Double(totalBytes))
    }

    func report(_ title: String, _ fraction: Double?, force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastReport) > 0.1 else { return }
        lastReport = now
        DispatchQueue.main.async { [self] in
            notify(Status(title: title, fraction: fraction, queued: max(0, queued - 1)))
        }
    }

    // MARK: - copyfile

    private static let copyCallback: copyfile_callback_t = { what, stage, state, src, _, ctx in
        let ops = Unmanaged<FileOperations>.fromOpaque(ctx!).takeUnretainedValue()
        return ops.copyProgress(what: what, stage: stage, state: state, src: src)
    }

    private func copyProgress(what: Int32, stage: Int32, state: copyfile_state_t?,
                              src: UnsafePointer<CChar>?) -> Int32 {
        if stage == COPYFILE_ERR {
            let name = src.map { String(cString: $0) } ?? "?"
            copyErrors.append("\((name as NSString).lastPathComponent): \(String(cString: strerror(errno)))")
            return cancelled ? COPYFILE_QUIT : COPYFILE_SKIP
        }
        if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS {
            var copied: off_t = 0
            copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
            currentFileCopied = copied
            report(currentTitle, fraction)
        } else if what == COPYFILE_RECURSE_FILE && stage == COPYFILE_FINISH {
            // Use the source size rather than bytes copied, so clones count too.
            var entry: UnsafeMutablePointer<FTSENT>?
            if copyfile_state_get(state, UInt32(COPYFILE_STATE_RECURSIVE_SRC_FTSENT), &entry) == 0,
               let stat = entry?.pointee.fts_statp {
                innerFinished += Int64(stat.pointee.st_size)
            }
            currentFileCopied = 0
            report(currentTitle, fraction)
        }
        return cancelled ? COPYFILE_QUIT : COPYFILE_CONTINUE
    }

    func copy(_ source: URL, to target: URL) throws {
        innerFinished = 0
        currentFileCopied = 0
        defer { innerFinished = 0; currentFileCopied = 0 }
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB),
                           unsafeBitCast(Self.copyCallback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX),
                           Unmanaged.passUnretained(self).toOpaque())
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_CLONE | COPYFILE_NOFOLLOW_SRC)
        if copyfile(source.path, target.path, state, flags) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    // MARK: - Conflicts

    /// The URL to write to when `target` may already exist: asks (or applies
    /// "apply to all"), clears the way for Replace, renames for Keep Both.
    /// Nil means skip this item.
    func resolveConflict(_ target: URL, policy: inout ConflictChoice?, errors: inout [String],
                         exists: (URL) -> Bool = FileOperations.exists,
                         remove: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) -> URL? {
        guard exists(target) else { return target }
        let choice = policy ?? askConflict(target)
        if choice.applyToAll { policy = choice }
        switch choice.action {
        case .skip:
            return nil
        case .cancel:
            cancelled = true
            return nil
        case .keepBoth:
            return Self.uniqueURL(for: target, suffix: nil, exists: exists)
        case .replace:
            do {
                try remove(target)
                return target
            } catch {
                errors.append("\(target.lastPathComponent): \(error.localizedDescription)")
                return nil
            }
        }
    }

    struct ConflictChoice {
        enum Action { case replace, keepBoth, skip, cancel }
        let action: Action
        let applyToAll: Bool
    }

    private func askConflict(_ target: URL) -> ConflictChoice {
        DispatchQueue.main.sync {
            let alert = NSAlert()
            alert.messageText = "“\(target.lastPathComponent)” already exists in “\(target.deletingLastPathComponent().lastPathComponent)”."
            alert.informativeText = "Replacing it will permanently delete the existing item."
            for title in ["Replace", "Keep Both", "Skip", "Cancel"] { alert.addButton(withTitle: title) }
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Apply to all"
            let response = alert.runModal()
            let actions: [ConflictChoice.Action] = [.replace, .keepBoth, .skip, .cancel]
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            let action = actions.indices.contains(index) ? actions[index] : .cancel
            return ConflictChoice(action: action, applyToAll: alert.suppressionButton?.state == .on)
        }
    }

    // MARK: - Helpers

    static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// A real folder, not a symlink to one.
    static func isDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// "name 2.ext", "name 3.ext", … or "name copy.ext", "name copy 2.ext", …
    static func uniqueURL(for url: URL, suffix: String?, exists: (URL) -> Bool = FileOperations.exists) -> URL {
        let directory = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        var n = suffix == nil ? 2 : 1
        while true {
            var name = base
            if let suffix { name += " \(suffix)" }
            if n > 1 { name += " \(n)" }
            let candidate = directory.appendingPathComponent(ext.isEmpty ? name : "\(name).\(ext)")
            if !exists(candidate) { return candidate }
            n += 1
        }
    }

    static func totalSize(_ url: URL) -> Int64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return 0 }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return Int64(info.st_size) }
        var total: Int64 = 0
        let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey],
                                                        options: [], errorHandler: { _, _ in true })
        while let child = enumerator?.nextObject() as? URL {
            total += Int64((try? child.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }
}
