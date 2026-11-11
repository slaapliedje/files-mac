import AppKit

/// Copy, move and delete when either end is on an SFTP server.
extension FileOperations {
    private func connection(_ host: RemoteHost) throws -> SFTPConnection {
        try SFTPPool.shared.connection(for: host)
    }

    private func exists(_ url: URL) -> Bool {
        guard let (host, path) = Remote.split(url) else { return Self.exists(url) }
        return ((try? connection(host).lstatIfExists(path)) ?? nil) != nil
    }

    private func remove(_ url: URL) throws {
        guard let (host, path) = Remote.split(url) else { return try FileManager.default.removeItem(at: url) }
        try connection(host).removeTree(path)
    }

    private func size(of url: URL) -> Int64 {
        guard let (host, path) = Remote.split(url) else { return Self.totalSize(url) }
        return (try? connection(host).treeSize(path)) ?? 0
    }

    func runRemote(_ kind: Kind, _ sources: [URL], _ destination: URL?, _ name: String?) {
        var errors: [String] = []
        switch kind {
        case .trash, .delete, .extract:
            for (index, url) in sources.enumerated() where !cancelled {
                report("Deleting \(url.lastPathComponent)", Double(index) / Double(sources.count), force: true)
                do {
                    if let (host, path) = Remote.split(url) {
                        try connection(host).removeTree(path, isCancelled: { [self] in cancelled })
                    } else if kind == .trash {
                        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    } else {
                        try FileManager.default.removeItem(at: url)
                    }
                } catch let error as CocoaError where error.code == .userCancelled {
                    break
                } catch {
                    errors.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            }

        case .copy, .move:
            guard let destination else { return }
            let verb = kind == .move ? "Moving" : "Copying"
            report("Preparing…", nil, force: true)
            let sizes = sources.map(size(of:))
            totalBytes = sizes.reduce(0, +)
            finishedBytes = 0
            var policy: ConflictChoice?

            for (index, source) in sources.enumerated() {
                if cancelled { break }
                defer { finishedBytes += sizes[index] }
                currentTitle = "\(verb) \(source.lastPathComponent) (\(index + 1) of \(sources.count))"
                report(currentTitle, fraction, force: true)

                var target = destination.appendingPathComponent(sources.count == 1 ? name ?? source.lastPathComponent : source.lastPathComponent)
                let place = { (url: URL) in Remote.storable(url.isFileURL ? url.standardizedFileURL : url.standardized) }
                if place(target) == place(source) {
                    if kind == .move { continue }
                    target = Self.uniqueURL(for: target, suffix: "copy", exists: exists)
                } else if place(destination).hasPrefix(place(source) + "/") {
                    errors.append("\(source.lastPathComponent): can't \(kind == .move ? "move" : "copy") a folder into itself")
                    continue
                } else {
                    guard let resolved = resolveConflict(target, policy: &policy, errors: &errors,
                                                         exists: exists, remove: remove) else { continue }
                    target = resolved
                }

                do {
                    try transfer(source, to: target, move: kind == .move)
                } catch {
                    let wasCancelled = cancelled || (error as? CocoaError)?.code == .userCancelled
                    if wasCancelled {
                        try? remove(target)
                    } else {
                        errors.append("\(source.lastPathComponent): \(error.localizedDescription)")
                    }
                }
            }
        }
        showErrors(errors)
    }

    private func transfer(_ source: URL, to target: URL, move: Bool) throws {
        let progress: SFTPConnection.Progress = { [self] bytes in
            currentFileCopied = bytes
            report(currentTitle, fraction)
            return !cancelled
        }
        defer { currentFileCopied = 0 }
        switch (Remote.split(source), Remote.split(target)) {
        case (nil, nil):
            try copy(source, to: target)
            if move { try FileManager.default.removeItem(at: source) }

        case let (nil, (host, path)?):
            try connection(host).uploadTree(source, to: path, progress: progress)
            if move { try FileManager.default.removeItem(at: source) }

        case let ((host, path)?, nil):
            try connection(host).downloadTree(path, to: target, progress: progress)
            if move { try connection(host).removeTree(path) }

        case let ((sourceHost, sourcePath)?, (targetHost, targetPath)?):
            if move && sourceHost == targetHost {
                return try connection(sourceHost).rename(sourcePath, to: targetPath)
            }
            // SFTP v3 has no server-side copy: go through a local staging folder.
            let stage = FileManager.default.temporaryDirectory.appendingPathComponent("files-stage-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: stage) }
            let staged = stage.appendingPathComponent(source.lastPathComponent)
            var downloaded: Int64 = 0
            try connection(sourceHost).downloadTree(sourcePath, to: staged) { bytes in
                downloaded = bytes
                return progress(bytes / 2)
            }
            try connection(targetHost).uploadTree(staged, to: targetPath) { progress(downloaded / 2 + $0 / 2) }
            if move { try connection(sourceHost).removeTree(sourcePath) }
        }
    }

    /// Puts a saved cached copy back on the server (see `RemoteEdits`).
    /// `expecting` is the server's date when it was downloaded; if the file
    /// has changed on the server since, asks before overwriting.
    func enqueueUploadBack(_ local: URL, to remote: URL, expecting mtime: UInt32?) {
        guard let (host, path) = Remote.split(remote) else { return }
        schedule { [self] in
            currentTitle = "Uploading \(remote.lastPathComponent) to \(host.destination)"
            report(currentTitle, nil, force: true)
            do {
                let connection = try connection(host)
                if let mtime, let current = try connection.lstatIfExists(path)?.mtime, current != mtime {
                    let replace = DispatchQueue.main.sync {
                        let alert = NSAlert()
                        alert.messageText = "“\(remote.lastPathComponent)” changed on \(host.destination) since you opened it."
                        alert.informativeText = "Replace the server's version with yours?"
                        alert.addButton(withTitle: "Replace")
                        alert.addButton(withTitle: "Don't Upload")
                        return alert.runModal() == .alertFirstButtonReturn
                    }
                    guard replace else { return }
                }
                totalBytes = Int64((try? local.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                finishedBytes = 0
                try connection.uploadReplacing(local, to: path) { [self] bytes in
                    currentFileCopied = bytes
                    report(currentTitle, fraction)
                    return !cancelled
                }
                currentFileCopied = 0
                RemoteCache.setOrigin(local, remote: remote, mtime: try? connection.stat(path).mtime)
            } catch {
                showErrors(["\(remote.lastPathComponent): \(error.localizedDescription)"])
            }
        }
    }
}
