import AppKit
import NetFS
import Network

/// Network shares (SMB, AFP, NFS) mounted through macOS, so they get the
/// system login dialog, Keychain passwords and a real folder under /Volumes.
enum NetworkMounts {
    static let schemes: Set<String> = ["smb", "cifs", "afp", "nfs"]

    static func isShareURL(_ text: String) -> Bool {
        guard let scheme = URL(string: text)?.scheme?.lowercased() else { return false }
        return schemes.contains(scheme)
    }

    /// Mounts `url` (or finds it already mounted) and returns the local folder.
    /// Without a share in the URL, macOS asks which share to mount. Nil result
    /// with no error means the user cancelled.
    static func mount(_ url: URL, completion: @escaping (Result<URL?, Error>) -> Void) {
        if let existing = mountedFolder(for: url) { return completion(.success(existing)) }
        let open = NSMutableDictionary(dictionary: ["UIOption": "AllowUI"])
        let options = NSMutableDictionary(dictionary: ["AllowSubMounts": true])
        var request: AsyncRequestID?
        let status = NetFSMountURLAsync(url as CFURL, nil, nil, nil, open, options, &request, .main) { status, _, mounts in
            let points = (mounts as? [String]) ?? []
            switch status {
            case 0 where !points.isEmpty:
                completion(.success(URL(fileURLWithPath: points[0])))
            case 0, EEXIST:
                completion(mountedFolder(for: url).map { .success($0) }
                           ?? .failure(CocoaError(.fileReadNoSuchFile, userInfo: [NSURLErrorKey: url])))
            case ECANCELED, -128:   // userCanceledErr
                completion(.success(nil))
            default:
                completion(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(status),
                                            userInfo: [NSLocalizedDescriptionKey: "Couldn't connect to \(url.host ?? url.absoluteString) (error \(status))."])))
            }
        }
        if status != 0 {
            completion(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(status),
                                        userInfo: [NSLocalizedDescriptionKey: "Couldn't connect to \(url.absoluteString) (error \(status))."])))
        }
    }

    /// The mount point of an already-mounted share matching `url` (host and
    /// share name, ignoring case, user and the `.local`/Bonjour suffixes).
    static func mountedFolder(for url: URL) -> URL? {
        let wanted = shareKey(url)
        guard !wanted.share.isEmpty else { return nil }
        for volume in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeURLForRemountingKey], options: []) ?? [] {
            guard let remount = try? volume.resourceValues(forKeys: [.volumeURLForRemountingKey]).volumeURLForRemounting else { continue }
            let found = shareKey(remount)
            if found.host == wanted.host && found.share == wanted.share {
                // A sub-folder in the URL ("smb://nas/share/photos") opens there.
                let rest = url.pathComponents.dropFirst(2)
                return rest.reduce(volume) { $0.appendingPathComponent($1) }
            }
        }
        return nil
    }

    private static func shareKey(_ url: URL) -> (host: String, share: String) {
        var host = (url.host ?? "").lowercased()
        for suffix in ["._smb._tcp.local", "._afpovertcp._tcp.local", ".local"] where host.hasSuffix(suffix) {
            host.removeLast(suffix.count)
        }
        let share = url.pathComponents.dropFirst().first?.lowercased() ?? ""
        return (host, share)
    }
}

/// Mounted volumes for the Go menu, and ejecting them.
enum Volumes {
    struct Volume {
        let url: URL
        let name: String
        let isNetwork: Bool
        let icon: NSImage
    }

    static func list() -> [Volume] {
        let keys: [URLResourceKey] = [.volumeLocalizedNameKey, .volumeIsLocalKey, .volumeIsBrowsableKey, .effectiveIconKey]
        return (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? [])
            .compactMap { url in
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.volumeIsBrowsable != false else { return nil }
                return Volume(url: url, name: values.volumeLocalizedName ?? url.lastPathComponent,
                              isNetwork: values.volumeIsLocal == false,
                              icon: (values.effectiveIcon as? NSImage) ?? NSWorkspace.shared.icon(forFile: url.path))
            }
    }

    /// The volume containing `url`, unless that's the startup disk.
    static func ejectableVolume(containing url: URL) -> URL? {
        guard url.isFileURL, let volume = try? url.resourceValues(forKeys: [.volumeURLKey]).volume,
              volume.path != "/" else { return nil }
        return volume
    }

    /// Moves every lister off the volume (an open folder blocks unmounting),
    /// then ejects it.
    static func eject(_ volume: URL, completion: @escaping (Error?) -> Void) {
        let prefix = volume.standardizedFileURL.path
        for lister in ListerRegistry.shared.all where lister.directory.isFileURL {
            let path = lister.directory.standardizedFileURL.path
            if path == prefix || path.hasPrefix(prefix + "/") {
                lister.navigate(to: URL(fileURLWithPath: NSHomeDirectory()))
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try NSWorkspace.shared.unmountAndEjectDevice(at: volume) }
            DispatchQueue.main.async {
                if case .failure(let error) = result { completion(error) } else { completion(nil) }
            }
        }
    }

    /// Synology (and Samba with the recycle module) keeps deleted files in a
    /// `#recycle` folder at the root of the share.
    static func recycleBin(containing url: URL) -> URL? {
        guard let volume = ejectableVolume(containing: url) else { return nil }
        let bin = volume.appendingPathComponent("#recycle")
        return FileManager.default.fileExists(atPath: bin.path) ? bin : nil
    }
}

/// Servers advertised on the local network (Bonjour), for the Connect dialog.
final class NetworkBrowser {
    static let shared = NetworkBrowser()

    private var browsers: [NWBrowser] = []
    /// Service type → advertised names.
    private var found: [String: Set<String>] = [:]

    private static let types = ["_smb._tcp": "smb", "_sftp-ssh._tcp": "sftp", "_afpovertcp._tcp": "afp"]

    func start() {
        guard browsers.isEmpty else { return }
        for type in Self.types.keys {
            let browser = NWBrowser(for: .bonjour(type: type, domain: "local."), using: .tcp)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                self?.found[type] = Set(results.compactMap { result in
                    if case .service(let name, _, _, _) = result.endpoint { return name }
                    return nil
                })
            }
            browser.start(queue: .main)
            browsers.append(browser)
        }
    }

    /// "smb://nas.local", "sftp://pi.local", … excluding this Mac.
    var servers: [String] {
        let me = Host.current().localizedName
        var result: [String] = []
        for (type, scheme) in Self.types.sorted(by: { $0.value > $1.value }) {
            for name in (found[type] ?? []).sorted() where name != me {
                result.append("\(scheme)://\(Self.hostname(name))")
            }
        }
        return result
    }

    /// Whether `name` (as typed) is a host seen offering SMB but not SFTP.
    func onlySMB(_ name: String) -> Bool {
        let host = name.lowercased().replacingOccurrences(of: ".local", with: "")
        let smb = (found["_smb._tcp"] ?? []).map { Self.hostname($0).lowercased().replacingOccurrences(of: ".local", with: "") }
        let sftp = (found["_sftp-ssh._tcp"] ?? []).map { Self.hostname($0).lowercased().replacingOccurrences(of: ".local", with: "") }
        return smb.contains(host) && !sftp.contains(host)
    }

    /// Bonjour instance names are usually the host name (Synology, Samba,
    /// Linux); turn one into a `.local` name.
    private static func hostname(_ name: String) -> String {
        let cleaned = name.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" }
        return String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-")) + ".local"
    }
}

/// Files in cloud folders (Synology Drive, iCloud Drive, Dropbox, …) that
/// are only placeholders until downloaded.
enum CloudState {
    case downloaded, notDownloaded, downloading

    static let keys: [URLResourceKey] = [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey]

    /// Only cloud folders pay for the extra lookups.
    static func applies(to directory: URL) -> Bool {
        let path = directory.path
        return path.contains("/Library/CloudStorage/") || path.contains("/Library/Mobile Documents/")
    }

    init?(_ values: URLResourceValues) {
        guard values.isUbiquitousItem == true, let status = values.ubiquitousItemDownloadingStatus else { return nil }
        if values.ubiquitousItemIsDownloading == true {
            self = .downloading
        } else {
            self = status == .notDownloaded ? .notDownloaded : .downloaded
        }
    }

    /// The cloud folders under ~/Library/CloudStorage, plus iCloud Drive.
    static func locations() -> [(name: String, url: URL)] {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let storage = home.appendingPathComponent("Library/CloudStorage")
        var result = ((try? FileManager.default.contentsOfDirectory(at: storage, includingPropertiesForKeys: nil)) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { (FileManager.default.displayName(atPath: $0.path), $0) }
        let iCloud = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        if FileManager.default.fileExists(atPath: iCloud.path) { result.append(("iCloud Drive", iCloud)) }
        return result
    }
}
