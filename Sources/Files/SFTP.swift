import Foundation

/// An SFTP (protocol version 3) client that talks to `ssh -s sftp`, the way
/// sshfs does. Using the system ssh means ~/.ssh/config, keys, the agent,
/// ProxyJump and known_hosts all behave exactly as they do in a terminal.
/// Passwords and host-key questions go through SSH_ASKPASS (see `Askpass`).
///
/// Every call blocks until the server answers, so never call from the main thread.
final class SFTPConnection: @unchecked Sendable {
    let host: RemoteHost

    private let process = Process()
    private var input: FileHandle?
    private let writeQueue = DispatchQueue(label: "org.mmga.files.sftp.write")
    private let lock = NSLock()
    private var nextID: UInt32 = 1
    /// Reply handlers by request id. Type 0 means the connection died.
    private var pending: [UInt32: (UInt8, Reader) -> Void] = [:]
    private var dead = false
    private var stderrTail = ""
    private let versionReceived = DispatchSemaphore(value: 0)
    private(set) var extensions: [String: String] = [:]

    var isAlive: Bool { lock.withLock { !dead } }

    static let chunkSize = 32768
    static let maxOutstanding = 32

    init(host: RemoteHost) throws {
        self.host = host
        signal(SIGPIPE, SIG_IGN)
        guard !host.host.hasPrefix("-"), !host.host.contains(where: \.isWhitespace),
              !(host.user ?? "").hasPrefix("-") else {
            throw SFTPError(code: SFTPError.badHost, message: "Not a valid host name: \(host.host)")
        }

        // MMGA_FILES_SSH picks another ssh, e.g. Homebrew's.
        process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MMGA_FILES_SSH"] ?? "/usr/bin/ssh")
        var arguments = ["-x", "-a", "-T", "-oServerAliveInterval=15", "-oServerAliveCountMax=3"]
        if let port = host.port { arguments += ["-p", String(port)] }
        if let user = host.user { arguments += ["-l", user] }
        arguments += ["-s", "--", host.host, "sftp"]
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        if let executable = Bundle.main.executablePath {
            environment["SSH_ASKPASS"] = executable
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment["MMGA_FILES_ASKPASS"] = "1"
            environment["DISPLAY"] = environment["DISPLAY"] ?? ":0"
        }
        process.environment = environment

        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        input = stdin.fileHandleForWriting
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else { return }
            self.lock.withLock { self.stderrTail = String((self.stderrTail + String(decoding: data, as: UTF8.self)).suffix(2000)) }
        }
        process.terminationHandler = { [weak self] _ in
            stderr.fileHandleForReading.readabilityHandler = nil
            self?.die()
        }
        try process.run()

        let output = stdout.fileHandleForReading.fileDescriptor
        let reader = Thread { [weak self] in self?.readLoop(output) }
        reader.name = "sftp \(host.destination)"
        reader.start()

        var hello = Packet(type: Self.FXP_INIT)
        hello.u32(3)
        write(hello)
        // Long timeout: the user may be typing a password.
        if versionReceived.wait(timeout: .now() + 300) == .timedOut { close() }
        if !isAlive { throw connectionLost() }
    }

    deinit { close() }

    func close() {
        writeQueue.async { [input] in try? input?.close() }
        if process.isRunning { process.terminate() }
    }

    // MARK: - Wire

    private func readLoop(_ fd: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = read(fd, &chunk, chunk.count)
            if count <= 0 { break }
            buffer.append(chunk, count: count)
            while buffer.count >= 4 {
                let length = buffer.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                guard buffer.count >= 4 + length else { break }
                let body = Data(buffer.dropFirst(4).prefix(length))
                buffer.removeFirst(4 + length)
                dispatch(body)
            }
        }
        die()
    }

    private func dispatch(_ body: Data) {
        var reader = Reader(body)
        guard let type = try? reader.u8() else { return }
        if type == Self.FXP_VERSION {
            _ = try? reader.u32()
            var found: [String: String] = [:]
            while !reader.atEnd, let name = try? reader.string(), let value = try? reader.string() {
                found[name] = value
            }
            extensions = found
            versionReceived.signal()
            return
        }
        guard let id = try? reader.u32() else { return }
        let handler = lock.withLock { pending.removeValue(forKey: id) }
        handler?(type, reader)
    }

    private func die() {
        let handlers: [(UInt8, Reader) -> Void] = lock.withLock {
            dead = true
            defer { pending.removeAll() }
            return Array(pending.values)
        }
        handlers.forEach { $0(0, Reader(Data())) }
        versionReceived.signal()
    }

    private func connectionLost() -> SFTPError {
        Thread.sleep(forTimeInterval: 0.1)   // let stderr catch up
        let detail = lock.withLock { stderrTail }
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("**") }.last
        return SFTPError(code: SFTPError.connectionLost,
                         message: detail.map { "\(host.destination): \($0)" } ?? "Lost connection to \(host.destination)")
    }

    private func write(_ packet: Packet) {
        var framed = Data(capacity: packet.data.count + 4)
        let length = UInt32(packet.data.count)
        framed.append(contentsOf: [UInt8(length >> 24), UInt8(length >> 16 & 0xff), UInt8(length >> 8 & 0xff), UInt8(length & 0xff)])
        framed.append(packet.data)
        // Writes never block the caller (or the reader thread, which would deadlock).
        writeQueue.async { [input] in try? input?.write(contentsOf: framed) }
    }

    /// Sends a request; `handler` runs on the reader thread.
    private func send(_ type: UInt8, _ build: (inout Packet) -> Void, handler: @escaping (UInt8, Reader) -> Void) {
        var packet = Packet(type: type)
        let id: UInt32? = lock.withLock {
            guard !dead else { return nil }
            let id = nextID
            nextID &+= 1
            pending[id] = handler
            return id
        }
        guard let id else { return handler(0, Reader(Data())) }
        packet.u32(id)
        build(&packet)
        write(packet)
    }

    private func call(_ type: UInt8, _ build: (inout Packet) -> Void) throws -> (UInt8, Reader) {
        let done = DispatchSemaphore(value: 0)
        var reply: (UInt8, Reader) = (0, Reader(Data()))
        send(type, build) { type, reader in
            reply = (type, reader)
            done.signal()
        }
        done.wait()
        if reply.0 == 0 { throw connectionLost() }
        return reply
    }

    private func check(_ reply: (UInt8, Reader), _ path: String?) throws {
        var (type, reader) = reply
        guard type == Self.FXP_STATUS else { throw SFTPError(code: SFTPError.badMessage, message: "Unexpected reply", path: path) }
        let code = try reader.u32()
        guard code == SFTPError.ok else { throw SFTPError(code: code, message: (try? reader.string()) ?? "", path: path) }
    }

    private func expect(_ wanted: UInt8, _ reply: (UInt8, Reader), _ path: String?) throws -> Reader {
        guard reply.0 == wanted else {
            try check(reply, path)
            throw SFTPError(code: SFTPError.badMessage, message: "Unexpected reply", path: path)
        }
        return reply.1
    }

    // MARK: - Requests

    func realpath(_ path: String) throws -> String {
        var reader = try expect(Self.FXP_NAME, call(Self.FXP_REALPATH) { $0.string(path) }, path)
        _ = try reader.u32()
        return try reader.string()
    }

    func stat(_ path: String) throws -> SFTPAttributes {
        var reader = try expect(Self.FXP_ATTRS, call(Self.FXP_STAT) { $0.string(path) }, path)
        return try reader.attributes()
    }

    func lstat(_ path: String) throws -> SFTPAttributes {
        var reader = try expect(Self.FXP_ATTRS, call(Self.FXP_LSTAT) { $0.string(path) }, path)
        return try reader.attributes()
    }

    /// Nil if nothing is there; other errors still throw.
    func lstatIfExists(_ path: String) throws -> SFTPAttributes? {
        do {
            return try lstat(path)
        } catch let error as SFTPError where error.code == SFTPError.noSuchFile {
            return nil
        }
    }

    func list(_ path: String) throws -> [(name: String, attributes: SFTPAttributes)] {
        var opened = try expect(Self.FXP_HANDLE, call(Self.FXP_OPENDIR) { $0.string(path) }, path)
        let handle = try opened.dataString()
        defer { closeHandle(handle) }
        var result: [(String, SFTPAttributes)] = []
        while true {
            let reply = try call(Self.FXP_READDIR) { $0.string(handle) }
            if reply.0 == Self.FXP_STATUS {
                var reader = reply.1
                if try reader.u32() == SFTPError.eof { break }
                try check(reply, path)
            }
            var reader = try expect(Self.FXP_NAME, reply, path)
            for _ in 0..<(try reader.u32()) {
                let name = try reader.string()
                _ = try reader.string()   // ls -l style long name
                let attributes = try reader.attributes()
                if name != "." && name != ".." { result.append((name, attributes)) }
            }
        }
        return result
    }

    private func closeHandle(_ handle: Data) {
        _ = try? call(Self.FXP_CLOSE) { $0.string(handle) }
    }

    func mkdir(_ path: String, permissions: UInt32 = 0o755) throws {
        try check(call(Self.FXP_MKDIR) { $0.string(path); $0.attributes(SFTPAttributes(permissions: permissions)) }, path)
    }

    func rmdir(_ path: String) throws {
        try check(call(Self.FXP_RMDIR) { $0.string(path) }, path)
    }

    func remove(_ path: String) throws {
        try check(call(Self.FXP_REMOVE) { $0.string(path) }, path)
    }

    /// Fails if `to` exists, as the protocol says.
    func rename(_ from: String, to: String) throws {
        try check(call(Self.FXP_RENAME) { $0.string(from); $0.string(to) }, from)
    }

    /// Replaces `to` atomically where the server supports it (OpenSSH does).
    func replace(_ from: String, with to: String) throws {
        if extensions["posix-rename@openssh.com"] != nil {
            try check(call(Self.FXP_EXTENDED) { $0.string("posix-rename@openssh.com"); $0.string(from); $0.string(to) }, from)
        } else {
            if try lstatIfExists(to) != nil { try remove(to) }
            try rename(from, to: to)
        }
    }

    func readlink(_ path: String) throws -> String {
        var reader = try expect(Self.FXP_NAME, call(Self.FXP_READLINK) { $0.string(path) }, path)
        _ = try reader.u32()
        return try reader.string()
    }

    /// OpenSSH takes the arguments in the opposite order to the draft spec:
    /// the link's contents first, then where to create it.
    func symlink(_ path: String, pointingTo target: String) throws {
        try check(call(Self.FXP_SYMLINK) { $0.string(target); $0.string(path) }, path)
    }

    func setAttributes(_ path: String, _ attributes: SFTPAttributes) throws {
        try check(call(Self.FXP_SETSTAT) { $0.string(path); $0.attributes(attributes) }, path)
    }

    private func open(_ path: String, flags: UInt32, permissions: UInt32? = nil) throws -> Data {
        var reader = try expect(Self.FXP_HANDLE, call(Self.FXP_OPEN) {
            $0.string(path)
            $0.u32(flags)
            $0.attributes(SFTPAttributes(permissions: permissions))
        }, path)
        return try reader.dataString()
    }

    // MARK: - Transfers

    /// `progress` gets the bytes done so far and returns false to cancel.
    typealias Progress = (Int64) -> Bool

    /// Downloads one regular file, keeping its date and permissions.
    func download(_ path: String, to local: URL, progress: Progress = { _ in true }) throws {
        let attributes = try stat(path)
        let handle = try open(path, flags: Self.FXF_READ)
        defer { closeHandle(handle) }
        let fd = Darwin.open(local.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }

        let state = NSCondition()
        var next: UInt64 = 0, outstanding = 0, done: Int64 = 0
        var eof = false
        var failure: Error?

        func request(_ offset: UInt64, _ length: Int) {
            outstanding += 1
            send(Self.FXP_READ, { $0.string(handle); $0.u64(offset); $0.u32(UInt32(length)) }) { type, reader in
                var reader = reader
                state.lock()
                defer { outstanding -= 1; state.signal(); state.unlock() }
                switch type {
                case Self.FXP_DATA:
                    guard let data = try? reader.dataString() else { failure = SFTPError(code: SFTPError.badMessage, message: "Bad data", path: path); return }
                    let written = data.withUnsafeBytes { pwrite(fd, $0.baseAddress, data.count, off_t(offset)) }
                    guard written == data.count else { failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO); return }
                    done += Int64(data.count)
                    // Short read: ask again for the rest of this range.
                    if data.count < length && failure == nil { request(offset + UInt64(data.count), length - data.count) }
                case Self.FXP_STATUS:
                    let code = (try? reader.u32()) ?? SFTPError.failure
                    if code == SFTPError.eof { eof = true } else {
                        failure = SFTPError(code: code, message: (try? reader.string()) ?? "", path: path)
                    }
                case 0:
                    failure = self.connectionLost()
                default:
                    failure = SFTPError(code: SFTPError.badMessage, message: "Unexpected reply", path: path)
                }
            }
        }

        state.lock()
        var cancelled = false
        while !eof && failure == nil && !cancelled {
            while outstanding < Self.maxOutstanding && !eof {
                request(next, Self.chunkSize)
                next += UInt64(Self.chunkSize)
            }
            state.wait()
            let soFar = done
            state.unlock()
            cancelled = !progress(soFar)
            state.lock()
        }
        while outstanding > 0 { state.wait() }
        state.unlock()

        if cancelled { throw CocoaError(.userCancelled) }
        if let failure { throw failure }
        _ = progress(done)
        apply(attributes, toLocal: local)
    }

    /// Uploads one regular file, keeping its date and permissions.
    func upload(_ local: URL, to path: String, progress: Progress = { _ in true }) throws {
        let fd = Darwin.open(local.path, O_RDONLY)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        var info = Darwin.stat()
        guard fstat(fd, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let permissions = UInt32(info.st_mode) & 0o7777
        let handle = try open(path, flags: Self.FXF_WRITE | Self.FXF_CREAT | Self.FXF_TRUNC, permissions: permissions)

        let state = NSCondition()
        var outstanding = 0, done: Int64 = 0
        var failure: Error?
        var offset: UInt64 = 0
        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)
        var cancelled = false

        state.lock()
        while failure == nil && !cancelled {
            while outstanding >= Self.maxOutstanding && failure == nil { state.wait() }
            if failure != nil { break }
            state.unlock()
            let count = pread(fd, &buffer, buffer.count, off_t(offset))
            state.lock()
            if count < 0 { failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO); break }
            if count == 0 { break }
            let data = Data(buffer.prefix(count))
            let at = offset
            offset += UInt64(count)
            outstanding += 1
            state.unlock()
            send(Self.FXP_WRITE, { $0.string(handle); $0.u64(at); $0.string(data) }) { type, reader in
                var reader = reader
                state.lock()
                defer { outstanding -= 1; state.signal(); state.unlock() }
                if type == 0 { failure = self.connectionLost(); return }
                let code = type == Self.FXP_STATUS ? ((try? reader.u32()) ?? SFTPError.failure) : SFTPError.badMessage
                if code == SFTPError.ok { done += Int64(data.count) } else if failure == nil {
                    failure = SFTPError(code: code, message: (try? reader.string()) ?? "", path: path)
                }
            }
            state.lock()
            let soFar = done
            state.unlock()
            cancelled = !progress(soFar)
            state.lock()
        }
        while outstanding > 0 { state.wait() }
        state.unlock()
        closeHandle(handle)

        if cancelled { throw CocoaError(.userCancelled) }
        if let failure { throw failure }
        _ = progress(done)
        try? setAttributes(path, SFTPAttributes(permissions: permissions,
                                                atime: UInt32(clamping: info.st_atimespec.tv_sec),
                                                mtime: UInt32(clamping: info.st_mtimespec.tv_sec)))
    }

    private func apply(_ attributes: SFTPAttributes, toLocal local: URL) {
        var values: [FileAttributeKey: Any] = [:]
        if let permissions = attributes.permissions { values[.posixPermissions] = Int(permissions & 0o7777) }
        if let mtime = attributes.mtime { values[.modificationDate] = Date(timeIntervalSince1970: TimeInterval(mtime)) }
        try? FileManager.default.setAttributes(values, ofItemAtPath: local.path)
    }

    // MARK: - Trees

    /// Bytes in regular files below `path` (or the file itself).
    func treeSize(_ path: String) throws -> Int64 {
        let attributes = try lstat(path)
        guard attributes.isDirectory else { return Int64(attributes.size ?? 0) }
        return try list(path).reduce(0) { total, entry in
            total + (entry.attributes.isDirectory ? try treeSize(join(path, entry.name)) : Int64(entry.attributes.size ?? 0))
        }
    }

    /// Copies a remote file, folder or symlink to `local`, which must not exist.
    func downloadTree(_ path: String, to local: URL, progress: @escaping Progress = { _ in true }) throws {
        var base: Int64 = 0
        func walk(_ path: String, _ local: URL, _ attributes: SFTPAttributes) throws {
            if attributes.isSymlink {
                try FileManager.default.createSymbolicLink(atPath: local.path, withDestinationPath: readlink(path))
            } else if attributes.isDirectory {
                try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
                for entry in try list(path) {
                    try walk(join(path, entry.name), local.appendingPathComponent(entry.name), entry.attributes)
                }
                apply(attributes, toLocal: local)
            } else {
                let start = base
                try download(path, to: local) { progress(start + $0) }
                base += Int64(attributes.size ?? 0)
                if !progress(base) { throw CocoaError(.userCancelled) }
            }
        }
        try walk(path, local, lstat(path))
    }

    /// Copies a local file, folder or symlink to `path`, which must not exist.
    func uploadTree(_ local: URL, to path: String, progress: @escaping Progress = { _ in true }) throws {
        var base: Int64 = 0
        func walk(_ local: URL, _ path: String) throws {
            var info = Darwin.stat()
            guard Darwin.lstat(local.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                try symlink(path, pointingTo: FileManager.default.destinationOfSymbolicLink(atPath: local.path))
            case S_IFDIR:
                try mkdir(path, permissions: UInt32(info.st_mode) & 0o7777 | 0o700)
                let names = try FileManager.default.contentsOfDirectory(atPath: local.path)
                for name in names { try walk(local.appendingPathComponent(name), join(path, name)) }
                try? setAttributes(path, SFTPAttributes(permissions: UInt32(info.st_mode) & 0o7777,
                                                        atime: UInt32(clamping: info.st_atimespec.tv_sec),
                                                        mtime: UInt32(clamping: info.st_mtimespec.tv_sec)))
            case S_IFREG:
                let start = base
                try upload(local, to: path) { progress(start + $0) }
                base += Int64(info.st_size)
                if !progress(base) { throw CocoaError(.userCancelled) }
            default:
                break   // sockets, devices, fifos
            }
        }
        try walk(local, path)
    }

    /// Uploads to a temporary name next to `path`, then renames over it.
    func uploadReplacing(_ local: URL, to path: String, progress: @escaping Progress = { _ in true }) throws {
        let name = (path as NSString).lastPathComponent
        let temp = join((path as NSString).deletingLastPathComponent, ".\(name).files-\(UUID().uuidString.prefix(8))")
        do {
            try upload(local, to: temp, progress: progress)
            try replace(temp, with: path)
        } catch {
            try? remove(temp)
            throw error
        }
    }

    func removeTree(_ path: String, isCancelled: () -> Bool = { false }) throws {
        if isCancelled() { throw CocoaError(.userCancelled) }
        let attributes = try lstat(path)
        if attributes.isDirectory {
            for entry in try list(path) { try removeTree(join(path, entry.name), isCancelled: isCancelled) }
            try rmdir(path)
        } else {
            try remove(path)
        }
    }

    /// Creates `path` and any missing parents.
    func makeDirectories(_ path: String) throws {
        var current = path.hasPrefix("/") ? "" : "."
        for part in path.split(separator: "/") {
            current += "/" + part
            if try lstatIfExists(current) == nil { try mkdir(current) }
        }
    }

    func join(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    // MARK: - Protocol constants

    static let FXP_INIT: UInt8 = 1, FXP_VERSION: UInt8 = 2, FXP_OPEN: UInt8 = 3, FXP_CLOSE: UInt8 = 4
    static let FXP_READ: UInt8 = 5, FXP_WRITE: UInt8 = 6, FXP_LSTAT: UInt8 = 7, FXP_SETSTAT: UInt8 = 9
    static let FXP_OPENDIR: UInt8 = 11, FXP_READDIR: UInt8 = 12, FXP_REMOVE: UInt8 = 13, FXP_MKDIR: UInt8 = 14
    static let FXP_RMDIR: UInt8 = 15, FXP_REALPATH: UInt8 = 16, FXP_STAT: UInt8 = 17, FXP_RENAME: UInt8 = 18
    static let FXP_READLINK: UInt8 = 19, FXP_SYMLINK: UInt8 = 20, FXP_STATUS: UInt8 = 101, FXP_HANDLE: UInt8 = 102
    static let FXP_DATA: UInt8 = 103, FXP_NAME: UInt8 = 104, FXP_ATTRS: UInt8 = 105, FXP_EXTENDED: UInt8 = 200
    static let FXF_READ: UInt32 = 0x01, FXF_WRITE: UInt32 = 0x02, FXF_CREAT: UInt32 = 0x08, FXF_TRUNC: UInt32 = 0x10
}

struct SFTPAttributes {
    var size: UInt64?
    var permissions: UInt32?
    var atime: UInt32?
    var mtime: UInt32?

    init(size: UInt64? = nil, permissions: UInt32? = nil, atime: UInt32? = nil, mtime: UInt32? = nil) {
        self.size = size
        self.permissions = permissions
        self.atime = atime
        self.mtime = mtime
    }

    private var format: UInt32 { (permissions ?? 0) & 0o170000 }
    var isDirectory: Bool { format == 0o040000 }
    var isSymlink: Bool { format == 0o120000 }
    var modified: Date? { mtime.map { Date(timeIntervalSince1970: TimeInterval($0)) } }

    static let flagSize: UInt32 = 0x1, flagUIDGID: UInt32 = 0x2, flagPermissions: UInt32 = 0x4
    static let flagTimes: UInt32 = 0x8, flagExtended: UInt32 = 0x8000_0000
}

struct SFTPError: LocalizedError {
    static let ok: UInt32 = 0, eof: UInt32 = 1, noSuchFile: UInt32 = 2, permissionDenied: UInt32 = 3
    static let failure: UInt32 = 4, badMessage: UInt32 = 5, connectionLost: UInt32 = 7, unsupported: UInt32 = 8
    static let badHost: UInt32 = 1000

    let code: UInt32
    let message: String
    var path: String?

    var errorDescription: String? {
        let text: String
        switch code {
        case Self.noSuchFile: text = "No such file or folder"
        case Self.permissionDenied: text = "Permission denied"
        case Self.unsupported: text = "Not supported by the server"
        default: text = message.isEmpty ? "SFTP error \(code)" : message
        }
        return path.map { "\(text): \($0)" } ?? text
    }
}

/// Builds one SFTP packet (without the length prefix).
struct Packet {
    var data = Data()

    init(type: UInt8) { data.append(type) }

    mutating func u32(_ value: UInt32) {
        data.append(contentsOf: [UInt8(value >> 24), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)])
    }

    mutating func u64(_ value: UInt64) {
        u32(UInt32(value >> 32))
        u32(UInt32(value & 0xffff_ffff))
    }

    mutating func string(_ value: String) { string(Data(value.utf8)) }

    mutating func string(_ value: Data) {
        u32(UInt32(value.count))
        data.append(value)
    }

    mutating func attributes(_ value: SFTPAttributes) {
        var flags: UInt32 = 0
        if value.size != nil { flags |= SFTPAttributes.flagSize }
        if value.permissions != nil { flags |= SFTPAttributes.flagPermissions }
        if value.mtime != nil { flags |= SFTPAttributes.flagTimes }
        u32(flags)
        if let size = value.size { u64(size) }
        if let permissions = value.permissions { u32(permissions) }
        if let mtime = value.mtime {
            u32(value.atime ?? mtime)
            u32(mtime)
        }
    }
}

/// Reads fields out of a reply.
struct Reader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        offset = data.startIndex
    }

    var atEnd: Bool { offset >= data.endIndex }

    private mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, offset + count <= data.endIndex else {
            throw SFTPError(code: SFTPError.badMessage, message: "Truncated reply")
        }
        defer { offset += count }
        return data[offset..<offset + count]
    }

    mutating func u8() throws -> UInt8 { try take(1).first! }
    mutating func u32() throws -> UInt32 { try take(4).reduce(0) { $0 << 8 | UInt32($1) } }
    mutating func u64() throws -> UInt64 { try take(8).reduce(0) { $0 << 8 | UInt64($1) } }
    mutating func dataString() throws -> Data { Data(try take(Int(try u32()))) }
    mutating func string() throws -> String { String(decoding: try dataString(), as: UTF8.self) }

    mutating func attributes() throws -> SFTPAttributes {
        let flags = try u32()
        var result = SFTPAttributes()
        if flags & SFTPAttributes.flagSize != 0 { result.size = try u64() }
        if flags & SFTPAttributes.flagUIDGID != 0 { _ = try u32(); _ = try u32() }
        if flags & SFTPAttributes.flagPermissions != 0 { result.permissions = try u32() }
        if flags & SFTPAttributes.flagTimes != 0 {
            result.atime = try u32()
            result.mtime = try u32()
        }
        if flags & SFTPAttributes.flagExtended != 0 {
            for _ in 0..<(try u32()) {
                _ = try dataString()
                _ = try dataString()
            }
        }
        return result
    }
}

/// One connection per host, shared by every lister and job, reopened if it drops.
final class SFTPPool: @unchecked Sendable {
    static let shared = SFTPPool()
    private var connections: [RemoteHost: SFTPConnection] = [:]
    private let lock = NSLock()
    /// Serializes connecting, so two listers don't ask for the same password twice.
    private let connectLock = NSLock()

    func connection(for host: RemoteHost) throws -> SFTPConnection {
        if let existing = lock.withLock({ connections[host] }), existing.isAlive { return existing }
        connectLock.lock()
        defer { connectLock.unlock() }
        if let existing = lock.withLock({ connections[host] }), existing.isAlive { return existing }
        let connection = try SFTPConnection(host: host)
        lock.withLock { connections[host] = connection }
        return connection
    }

    func closeAll() {
        let all = lock.withLock { () -> [SFTPConnection] in
            defer { connections.removeAll() }
            return Array(connections.values)
        }
        all.forEach { $0.close() }
    }
}
