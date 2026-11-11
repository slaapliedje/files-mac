import AppKit

/// SOURCE and DEST are global, as in Opus: the most recently activated lister
/// in any window is SOURCE, the one before it is DEST, and the rest are OFF.
final class ListerRegistry {
    static let shared = ListerRegistry()

    /// Most recently activated first.
    private var listers: [ListerViewController] = []

    var all: [ListerViewController] { listers }
    var source: ListerViewController? { listers.first }
    var dest: ListerViewController? { listers.dropFirst().first }

    func add(_ lister: ListerViewController) {
        guard !listers.contains(where: { $0 === lister }) else { return }
        listers.append(lister)
        updateRoles()
    }

    func remove(_ lister: ListerViewController) {
        listers.removeAll { $0 === lister }
        updateRoles()
    }

    func activate(_ lister: ListerViewController) {
        guard listers.first !== lister else { return }
        listers.removeAll { $0 === lister }
        listers.insert(lister, at: 0)
        updateRoles()
    }

    /// Where "the other lister" is for `lister`: DEST if it's SOURCE, otherwise SOURCE.
    func counterpart(of lister: ListerViewController) -> ListerViewController? {
        lister === source ? dest : source
    }

    private func updateRoles() {
        for (index, lister) in listers.enumerated() {
            lister.role = index == 0 ? .source : (index == 1 ? .dest : .off)
        }
    }
}

/// A window's arrangement: one or two listers, plus whether the terminal is open.
struct WindowLayout: Codable {
    var frame: String?
    var paths: [String]
    var terminal = false
}

/// The window set restored at launch, plus named layouts (Opus "environments").
enum Session {
    /// Post when anything that's part of the session changes; it gets saved shortly after.
    static let changed = Notification.Name("org.mmga.files.sessionChanged")
    private static let defaults = UserDefaults.standard

    static func load() -> [WindowLayout]? {
        guard let data = defaults.data(forKey: "session"),
              let layouts = try? JSONDecoder().decode([WindowLayout].self, from: data),
              !layouts.isEmpty else { return nil }
        return layouts
    }

    static func save(_ layouts: [WindowLayout]) {
        defaults.set(try? JSONEncoder().encode(layouts), forKey: "session")
    }

    static var named: [String: [WindowLayout]] {
        get {
            guard let data = defaults.data(forKey: "layouts") else { return [:] }
            return (try? JSONDecoder().decode([String: [WindowLayout]].self, from: data)) ?? [:]
        }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: "layouts") }
    }

    static var defaultLayout: WindowLayout {
        let home = NSHomeDirectory()
        let downloads = (home as NSString).appendingPathComponent("Downloads")
        // Pick up the v0.1/v0.2 per-side paths the first time.
        let left = Prefs.lastPath("left") ?? home
        let right = Prefs.lastPath("right") ?? downloads
        return WindowLayout(frame: nil, paths: [left, right])
    }
}
