import Foundation

/// Global view settings. Unlike Finder, these apply to every folder.
enum Prefs {
    static let changed = Notification.Name("org.mmga.files.prefsChanged")
    private static let defaults = UserDefaults.standard

    static func register() {
        defaults.register(defaults: [
            "showHidden": false,
            "sortKey": "name",
            "sortAscending": true,
        ])
    }

    private static func set(_ value: Any, _ key: String) {
        defaults.set(value, forKey: key)
        NotificationCenter.default.post(name: changed, object: nil)
    }

    static var showHidden: Bool {
        get { defaults.bool(forKey: "showHidden") }
        set { set(newValue, "showHidden") }
    }

    static var foldersFirst: Bool { Config.current.foldersFirst }

    static var sort: (key: String, ascending: Bool) {
        get { (defaults.string(forKey: "sortKey") ?? "name", defaults.bool(forKey: "sortAscending")) }
        set {
            defaults.set(newValue.key, forKey: "sortKey")
            set(newValue.ascending, "sortAscending")
        }
    }

    static func lastPath(_ side: String) -> String? { defaults.string(forKey: "path.\(side)") }
    static func setLastPath(_ path: String, _ side: String) { defaults.set(path, forKey: "path.\(side)") }
}
