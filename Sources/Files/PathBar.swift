import AppKit

/// Clickable breadcrumbs that turn into a text field (⌘L, click on empty space,
/// or the pencil button). The text field takes `~`, relative paths, pasted
/// file:// URLs and Tab completion.
final class PathBar: NSView, NSTextFieldDelegate {
    var onNavigate: ((String) -> Void)?
    var onFinish: (() -> Void)?
    var onBeginEditing: (() -> Void)?

    var url = URL(fileURLWithPath: NSHomeDirectory()) { didSet { refresh() } }

    private let crumbs = NSPathControl()
    private let field = NSTextField()
    private let editButton = NSButton()

    override init(frame: NSRect) {
        super.init(frame: frame)
        crumbs.pathStyle = .standard
        crumbs.focusRingType = .none
        crumbs.target = self
        crumbs.action = #selector(crumbClicked)
        crumbs.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        field.isHidden = true
        field.delegate = self
        field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.lineBreakMode = .byTruncatingHead
        field.cell?.isScrollable = true

        editButton.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: "Edit path")
        editButton.bezelStyle = .accessoryBarAction
        editButton.isBordered = false
        editButton.target = self
        editButton.action = #selector(beginEditing)
        editButton.toolTip = "Edit path (⌘L)"

        for view in [crumbs, field, editButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            crumbs.leadingAnchor.constraint(equalTo: leadingAnchor),
            crumbs.centerYAnchor.constraint(equalTo: centerYAnchor),
            crumbs.trailingAnchor.constraint(equalTo: editButton.leadingAnchor, constant: -4),
            field.leadingAnchor.constraint(equalTo: leadingAnchor),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.trailingAnchor.constraint(equalTo: editButton.leadingAnchor, constant: -4),
            editButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            editButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 24),
        ])
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func refresh() {
        let host = Remote.split(url)?.host
        crumbs.pathItems = url.pathComponents.enumerated().map { index, component in
            let item = NSPathControlItem()
            item.title = index == 0 && host != nil ? "\(host!.destination):/" : component
            return item
        }
        field.stringValue = Remote.display(url)
    }

    @objc private func crumbClicked() {
        guard let item = crumbs.clickedPathItem,
              let index = crumbs.pathItems.firstIndex(of: item) else {
            beginEditing()
            return
        }
        onNavigate?(NSString.path(withComponents: Array(url.pathComponents.prefix(index + 1))))
    }

    @objc func beginEditing() {
        onBeginEditing?()
        field.stringValue = Remote.display(url)
        crumbs.isHidden = true
        field.isHidden = false
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    private func endEditing() {
        field.isHidden = true
        crumbs.isHidden = false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        endEditing()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            let text = textView.string
            endEditing()
            onNavigate?(text)
            onFinish?()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            endEditing()
            onFinish?()
            return true
        case #selector(NSResponder.insertTab(_:)):
            complete(textView)
            return true
        default:
            return false
        }
    }

    /// Shell-style completion: extend to the longest common prefix.
    private func complete(_ textView: NSTextView) {
        guard url.isFileURL else { return NSSound.beep() }
        let text = (textView.string as NSString).expandingTildeInPath
        let directory = text.hasSuffix("/") ? text : (text as NSString).deletingLastPathComponent
        let prefix = text.hasSuffix("/") ? "" : (text as NSString).lastPathComponent
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
            .filter { $0.hasPrefix(prefix) && (Prefs.showHidden || prefix.hasPrefix(".") || !$0.hasPrefix(".")) }
            .sorted()
        guard var common = names.first else {
            NSSound.beep()
            return
        }
        for name in names.dropFirst() { common = common.commonPrefix(with: name) }
        var completed = (directory as NSString).appendingPathComponent(common)
        var isDirectory: ObjCBool = false
        if names.count == 1, FileManager.default.fileExists(atPath: completed, isDirectory: &isDirectory),
           isDirectory.boolValue {
            completed += "/"
        }
        if names.count > 1 && common == prefix { NSSound.beep() }
        textView.string = completed
        textView.setSelectedRange(NSRange(location: (completed as NSString).length, length: 0))
    }
}
