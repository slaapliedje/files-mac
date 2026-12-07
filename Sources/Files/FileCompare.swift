import AppKit
import UniformTypeIdentifiers

/// Comparing two files side by side, as in Total Commander (and Files for the
/// Atari): text line by line with the lines lined up, anything else as hex.
enum FileDiff {
    enum Kind { case same, changed, leftOnly, rightOnly }

    /// One screen row: a line from each side, or a gap on one of them.
    struct Row {
        var a: Int?
        var b: Int?
        var kind: Kind
        func index(_ side: Int) -> Int? { side == 0 ? a : b }
    }

    static func rows(_ a: [String], _ b: [String]) -> [Row] {
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in b.difference(from: a) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var rows: [Row] = []
        var i = 0, j = 0
        while i < a.count || j < b.count {
            let gap = i >= a.count || j >= b.count
            if gap || removed.contains(i) || inserted.contains(j) {
                var dels: [Int] = [], ins: [Int] = []
                while i < a.count && (removed.contains(i) || j >= b.count) { dels.append(i); i += 1 }
                while j < b.count && (inserted.contains(j) || i >= a.count) { ins.append(j); j += 1 }
                if dels.isEmpty && ins.isEmpty { break }   // can't happen; never spin
                for k in 0..<max(dels.count, ins.count) {
                    let x = k < dels.count ? dels[k] : nil, y = k < ins.count ? ins[k] : nil
                    rows.append(Row(a: x, b: y, kind: x != nil && y != nil ? .changed : (x != nil ? .leftOnly : .rightOnly)))
                }
            } else {
                rows.append(Row(a: i, b: j, kind: .same))
                i += 1
                j += 1
            }
        }
        return rows
    }

    /// The part of two changed lines that differs (columns into each), found
    /// from what they have in common at the start and the end.
    static func changedSpan(_ x: [Character], _ y: [Character]) -> (Range<Int>, Range<Int>) {
        var start = 0
        while start < x.count && start < y.count && x[start] == y[start] { start += 1 }
        var ex = x.count, ey = y.count
        while ex > start && ey > start && x[ex - 1] == y[ey - 1] { ex -= 1; ey -= 1 }
        return (start..<ex, start..<ey)
    }

    /// Tabs to the next multiple of 4, for drawing in a fixed-width font.
    static func columns(_ line: String) -> [Character] {
        var out: [Character] = []
        for c in line {
            if c == "\t" {
                repeat { out.append(" ") } while out.count % 4 != 0
            } else {
                out.append(c)
            }
        }
        return out
    }
}

/// A text file as loaded, so saving writes back the same line ends and encoding.
struct TextFile {
    var lines: [String]
    var crlf: Bool
    var finalNewline: Bool
    var encoding: String.Encoding

    /// nil for binary files (a NUL in the first 8 KB).
    init?(_ data: Data) {
        if data.prefix(8192).contains(0) { return nil }
        let text: String
        if let utf8 = String(data: data, encoding: .utf8) {
            text = utf8
            encoding = .utf8
        } else {
            text = String(data: data, encoding: .isoLatin1) ?? String(decoding: data, as: UTF8.self)
            encoding = .isoLatin1
        }
        let ns = text as NSString
        let crlfCount = ns.components(separatedBy: "\r\n").count - 1
        let lfCount = ns.components(separatedBy: "\n").count - 1
        crlf = crlfCount > 0 && crlfCount * 2 >= lfCount
        finalNewline = ns.hasSuffix("\n")
        var parts = ns.components(separatedBy: "\n").map { part -> String in
            (part as NSString).hasSuffix("\r") ? String((part as NSString).substring(to: (part as NSString).length - 1)) : part
        }
        if finalNewline || text.isEmpty { parts.removeLast() }
        lines = parts
    }

    var data: Data {
        let end = crlf ? "\r\n" : "\n"
        var text = lines.joined(separator: end)
        if finalNewline && !lines.isEmpty { text += end }
        return text.data(using: encoding) ?? Data(text.utf8)
    }
}

final class FileCompareWindowController: NSWindowController, NSWindowDelegate {
    private static var open: Set<FileCompareWindowController> = []

    /// Opens a compare window, or says the files are the same.
    static func compare(_ left: URL, _ right: URL) {
        let a: Data, b: Data
        do {
            a = try Data(contentsOf: left)
            b = try Data(contentsOf: right)
        } catch {
            NSAlert(error: error).runModal()
            return
        }
        if a == b {
            let alert = NSAlert()
            alert.messageText = "The files are identical"
            alert.informativeText = "\(left.path)\n\(right.path)"
            alert.runModal()
            return
        }
        let controller = FileCompareWindowController(urls: [left, right], data: [a, b])
        open.insert(controller)
        controller.showWindow(nil)
    }

    let urls: [URL]
    private(set) var data: [Data]
    private(set) var text: [TextFile?]
    /// The lines as they are on disk, to tell whether a side has unsaved copies.
    private var saved: [[String]] = [[], []]
    private(set) var dirty = [false, false]
    private var stamps: [Stamp?] = [nil, nil]
    private(set) var hex: Bool
    private(set) var rows: [FileDiff.Row] = []
    /// Row ranges that differ; in hex, ranges of hex rows.
    private(set) var blocks: [Range<Int>] = []
    /// The current difference (index into `blocks`), or nil.
    private(set) var current: Int?
    /// Which side Edit (and Tab) works on.
    private(set) var side = 0
    private(set) var bytesPerRow = 16
    private let undo = UndoManager()

    private struct Stamp: Equatable { let date: Date?; let size: Int? }

    private let view = FileCompareView()
    private let scroll = NSScrollView()
    private let headers = [NSTextField(labelWithString: ""), NSTextField(labelWithString: "")]
    private let summary = NSTextField(labelWithString: "")
    private var buttons: [String: NSButton] = [:]

    private init(urls: [URL], data: [Data]) {
        self.urls = urls
        self.data = data
        text = data.map(TextFile.init)
        hex = text.contains { $0 == nil }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.minSize = NSSize(width: 640, height: 300)
        window.isReleasedWhenClosed = false
        window.title = "\(urls[0].lastPathComponent) ↔ \(urls[1].lastPathComponent)"
        window.setFrameAutosaveName("FileCompare")
        super.init(window: window)
        window.delegate = self
        for i in 0..<2 {
            saved[i] = text[i]?.lines ?? []
            stamps[i] = Self.stamp(urls[i])
        }
        window.contentView = buildContent()
        view.controller = self
        if !window.setFrameUsingName("FileCompare") { window.center() }
        window.contentView?.layoutSubtreeIfNeeded()
        fitBytesPerRow()
        rebuild(near: 0)
        jump(to: blocks.isEmpty ? nil : 0)
        window.makeFirstResponder(view)
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Layout

    private func buildContent() -> NSView {
        func button(_ key: String, _ title: String, _ tip: String) -> NSButton {
            let b = NSButton(title: title, target: self, action: #selector(buttonPressed(_:)))
            b.identifier = NSUserInterfaceItemIdentifier(key)
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            b.toolTip = tip
            buttons[key] = b
            return b
        }
        func gap() -> NSView {
            let v = NSView()
            v.widthAnchor.constraint(equalToConstant: 10).isActive = true
            return v
        }
        let bar = NSStackView(views: [
            button("first", "First", "First difference"),
            button("prev", "Prev", "Previous difference (P)"),
            button("next", "Next", "Next difference (N)"),
            button("last", "Last", "Last difference"), gap(),
            button("toLeft", "◀ Copy", "Copy this difference to the left file (<)"),
            button("toRight", "Copy ▶", "Copy this difference to the right file (>)"),
            button("undo", "Undo", "Undo the last copy (U, ⌘Z)"),
            button("save", "Save", "Save the changed files (S, ⌘S); the old versions go to the Trash"), gap(),
            button("edit", "Edit", "Open the active file in your text editor (E)"),
            button("hex", "Hex", "Switch between text and hex (H)"),
            button("report", "Report", "Save a list of the differences (R)"),
            NSView(), summary,
        ])
        bar.spacing = 4
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 10)
        summary.textColor = .secondaryLabelColor
        summary.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        let head = NSStackView(views: headers)
        head.distribution = .fillEqually
        head.spacing = FileCompareView.gutter
        head.edgeInsets = NSEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        for (i, label) in headers.enumerated() {
            label.lineBreakMode = .byTruncatingHead
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
            label.wantsLayer = true
            label.layer?.cornerRadius = 3
            label.toolTip = "Click to make this side active (Tab)"
            let click = NSClickGestureRecognizer(target: self, action: #selector(headerClicked(_:)))
            label.addGestureRecognizer(click)
            label.tag = i
        }

        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        view.autoresizingMask = [.width]

        let stack = NSStackView(views: [bar, head, scroll])
        stack.orientation = .vertical
        stack.spacing = 0
        stack.alignment = .leading
        for v in [bar, head, scroll] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return stack
    }

    private func updateChrome() {
        for i in 0..<2 {
            let label = headers[i]
            label.stringValue = (dirty[i] ? "● " : "") + urls[i].path
            label.layer?.backgroundColor = i == side ? NSColor.controlAccentColor.withAlphaComponent(0.25).cgColor : nil
        }
        let n = blocks.count
        if let current {
            summary.stringValue = "Difference \(current + 1) of \(n)"
        } else {
            summary.stringValue = n == 1 ? "1 difference" : "\(n) differences"
        }
        buttons["hex"]?.title = hex ? "Text" : "Hex"
        buttons["hex"]?.isEnabled = !text.contains { $0 == nil }
        for key in ["toLeft", "toRight"] { buttons[key]?.isEnabled = !hex && current != nil }
        buttons["undo"]?.isEnabled = undo.canUndo
        buttons["save"]?.isEnabled = dirty[0] || dirty[1]
        window?.isDocumentEdited = dirty[0] || dirty[1]
    }

    // MARK: - Rows and differences

    var rowCount: Int { hex ? hexRowCount : rows.count }
    var hexRowCount: Int { (max(data[0].count, data[1].count) + bytesPerRow - 1) / bytesPerRow }

    /// 16 bytes a row when a side is wide enough for them, otherwise 8.
    private func fitBytesPerRow() {
        let odig = max(data[0].count, data[1].count) > 0xFFFFFF ? 8 : 6
        let columns = Int((scroll.contentSize.width - FileCompareView.gutter) / 2 / view.charWidth)
        let n = columns >= odig + 2 + 16 * 3 + 1 + 16 ? 16 : 8
        guard n != bytesPerRow else { return }
        let top = (view.visibleRect.minY / view.lineHeight).rounded(.down)
        let firstByte = Int(top) * bytesPerRow
        bytesPerRow = n
        if hex {
            rebuild(near: 0)
            scrollTo(row: firstByte / n, center: false)
        }
    }

    /// Recomputes rows and differences after loading, copying, undoing or
    /// switching views. `near`: a row to keep the current difference at.
    private func rebuild(near row: Int) {
        if hex {
            rows = []
            var list: [Range<Int>] = []
            let (a, b) = (data[0], data[1])
            var start: Int?
            func slice(_ d: Data, _ lo: Int, _ hi: Int) -> Data {
                d[d.startIndex + min(lo, d.count)..<d.startIndex + min(hi, d.count)]
            }
            for r in 0..<hexRowCount {
                let lo = r * bytesPerRow, hi = lo + bytesPerRow
                let differs = slice(a, lo, hi) != slice(b, lo, hi)
                if differs { if start == nil { start = r } } else if let s = start { list.append(s..<r); start = nil }
            }
            if let s = start { list.append(s..<hexRowCount) }
            blocks = list
        } else {
            rows = FileDiff.rows(text[0]?.lines ?? [], text[1]?.lines ?? [])
            var list: [Range<Int>] = []
            var start: Int?
            for (r, row) in rows.enumerated() {
                if row.kind != .same { if start == nil { start = r } } else if let s = start { list.append(s..<r); start = nil }
            }
            if let s = start { list.append(s..<rows.count) }
            blocks = list
        }
        for i in 0..<2 { dirty[i] = text[i] != nil && text[i]!.lines != saved[i] }
        current = blocks.firstIndex { $0.upperBound > row } ?? (blocks.isEmpty ? nil : blocks.count - 1)
        view.frame.size.height = max(CGFloat(rowCount) * view.lineHeight + 8, scroll.contentSize.height)
        view.needsDisplay = true
        updateChrome()
    }

    func block(containing row: Int) -> Int? { blocks.firstIndex { $0.contains(row) } }
    var currentRange: Range<Int>? { current.map { blocks[$0] } }

    private func jump(to index: Int?) {
        current = index
        if let index { scrollTo(row: blocks[index].lowerBound, center: true) }
        view.needsDisplay = true
        updateChrome()
    }

    private func step(_ direction: Int) {
        guard !blocks.isEmpty else { return NSSound.beep() }
        // From what's on screen when there's no current difference.
        let base = current ?? (direction > 0 ? -1 : blocks.count)
        let next = base + direction
        guard blocks.indices.contains(next) else { return NSSound.beep() }
        jump(to: next)
    }

    func scrollTo(row: Int, center: Bool) {
        let clip = scroll.contentView
        let y = CGFloat(row) * view.lineHeight
        let target = center ? y - clip.bounds.height / 3 : y
        let maxY = max(0, view.frame.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: min(max(0, target), maxY)))
        scroll.reflectScrolledClipView(clip)
    }

    // MARK: - Commands

    @objc private func buttonPressed(_ sender: NSButton) {
        run(sender.identifier?.rawValue ?? "")
        window?.makeFirstResponder(view)
    }

    @objc private func headerClicked(_ sender: NSClickGestureRecognizer) {
        if let tag = sender.view?.tag { setSide(tag) }
    }

    func setSide(_ newSide: Int) {
        side = newSide
        updateChrome()
        view.needsDisplay = true
    }

    func run(_ command: String) {
        switch command {
        case "first": jump(to: blocks.isEmpty ? nil : 0)
        case "prev": step(-1)
        case "next": step(1)
        case "last": jump(to: blocks.isEmpty ? nil : blocks.count - 1)
        case "toLeft": copyBlock(to: 0)
        case "toRight": copyBlock(to: 1)
        case "undo": if undo.canUndo { undo.undo() } else { NSSound.beep() }
        case "save": saveAll()
        case "edit": edit()
        case "hex": toggleHex()
        case "report": saveReport()
        case "side": setSide(1 - side)
        case "close": window?.performClose(nil)
        default: break
        }
    }

    /// Clicking a row makes that side active and its difference current.
    func clicked(row: Int, side clickedSide: Int) {
        setSide(clickedSide)
        if let b = block(containing: row) { current = b; view.needsDisplay = true; updateChrome() }
    }

    private func copyBlock(to target: Int) {
        guard !hex, text[0] != nil, text[1] != nil else {
            return info("Copying works on text files, in the text view.")
        }
        guard let range = currentRange else { return NSSound.beep() }
        let from = 1 - target
        var start = 0
        for row in rows[..<range.lowerBound].reversed() {
            if let i = row.index(target) { start = i + 1; break }
        }
        let replaced = rows[range].compactMap { $0.index(target) }.count
        let lines = rows[range].compactMap { $0.index(from) }.map { text[from]!.lines[$0] }
        var new = text[target]!.lines
        new.replaceSubrange(start..<start + replaced, with: lines)
        setLines(new, side: target, row: range.lowerBound, action: "Copy")
    }

    /// Replaces a side's lines, undoably.
    private func setLines(_ lines: [String], side target: Int, row: Int, action: String) {
        let old = text[target]!.lines
        let oldRow = currentRange?.lowerBound ?? row
        undo.registerUndo(withTarget: self) { $0.setLines(old, side: target, row: oldRow, action: action) }
        undo.setActionName(action)
        text[target]!.lines = lines
        rebuild(near: row)
        if let range = currentRange { scrollTo(row: range.lowerBound, center: true) }
    }

    @discardableResult
    private func saveAll() -> Bool {
        for i in 0..<2 where dirty[i] {
            guard write(i) else { return false }
        }
        rebuild(near: currentRange?.lowerBound ?? 0)
        return true
    }

    /// Writes a side back in place, with its own line ends and encoding; the
    /// version on disk goes to the Trash first.
    private func write(_ i: Int) -> Bool {
        guard let file = text[i] else { return true }
        let url = urls[i]
        do {
            try Self.copyToTrash(url)
            let out = file.data
            try out.write(to: url)
            data[i] = out
            saved[i] = file.lines
            stamps[i] = Self.stamp(url)
            return true
        } catch {
            NSAlert(error: error).runModal()
            return false
        }
    }

    private static func copyToTrash(_ url: URL) throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("FilesCompare-\(UUID().uuidString)")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(url.lastPathComponent)
        try fm.copyItem(at: url, to: copy)
        try fm.trashItem(at: copy, resultingItemURL: nil)
        try? fm.removeItem(at: folder)
    }

    private func edit() {
        let url = urls[side]
        if dirty[side] {
            let alert = NSAlert()
            alert.messageText = "Save your changes to “\(url.lastPathComponent)” before editing it?"
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn, saveAll() else { return }
        }
        guard let app = Self.editor(for: url, isText: text[side] != nil) else {
            return info("No app is set to open text files.")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration) { _, error in
            if let error { DispatchQueue.main.async { NSAlert(error: error).runModal() } }
        }
    }

    /// The app you've set to open plain text (your text editor), for text files;
    /// the file's own app for anything else. Never Files or View themselves.
    static func editor(for url: URL, isText: Bool) -> URL? {
        let workspace = NSWorkspace.shared
        func usable(_ app: URL?) -> URL? {
            guard let app, app != Bundle.main.bundleURL,
                  Bundle(url: app)?.bundleIdentifier != "org.mmga.View" else { return nil }
            return app
        }
        let own = usable(workspace.urlForApplication(toOpen: url))
        let plain = usable(workspace.urlForApplication(toOpen: .plainText))
        let textEdit = workspace.urlForApplication(withBundleIdentifier: "com.apple.TextEdit")
        return isText ? (plain ?? own ?? textEdit) : (own ?? plain ?? textEdit)
    }

    private func toggleHex() {
        guard !text.contains(where: { $0 == nil }) else { return NSSound.beep() }
        if !hex && (dirty[0] || dirty[1]) { return info("Save your changes first to see them in hex.") }
        hex.toggle()
        undo.removeAllActions()
        rebuild(near: 0)
        jump(to: blocks.isEmpty ? nil : 0)
    }

    private func saveReport() {
        if dirty[0] || dirty[1] { return info("Save your changes first for a report of them.") }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(urls[0].deletingPathExtension().lastPathComponent) differences.txt"
        panel.directoryURL = urls[0].deletingLastPathComponent()
        panel.allowedContentTypes = [.plainText]
        guard let window else { return }
        panel.beginSheetModal(for: window) { [self] response in
            guard response == .OK, let out = panel.url else { return }
            do { try report().write(to: out, atomically: true, encoding: .utf8) } catch { NSAlert(error: error).runModal() }
        }
    }

    /// "diff" style: each difference with its line numbers, < for the left file
    /// and > for the right; hex differences as offsets and bytes.
    func report() -> String {
        var out = "Comparing \(urls[0].path)\n     with \(urls[1].path)\n\n"
        if hex {
            let (a, b) = (data[0], data[1])
            for range in blocks {
                let lo = range.lowerBound * bytesPerRow, hi = range.upperBound * bytesPerRow
                for offset in lo..<hi {
                    let x = offset < a.count ? a[a.startIndex + offset] : nil
                    let y = offset < b.count ? b[b.startIndex + offset] : nil
                    guard x != y else { continue }
                    out += String(format: "%08X: ", offset)
                        + (x.map { String(format: "%02X", $0) } ?? "--") + " "
                        + (y.map { String(format: "%02X", $0) } ?? "--") + "\n"
                }
            }
        } else {
            let (a, b) = (text[0]?.lines ?? [], text[1]?.lines ?? [])
            func span(_ list: [Int]) -> String {
                guard let f = list.first, let l = list.last else { return "-" }
                return f == l ? "\(f + 1)" : "\(f + 1)-\(l + 1)"
            }
            for range in blocks {
                let left = rows[range].compactMap(\.a), right = rows[range].compactMap(\.b)
                out += "Lines \(span(left)) / \(span(right)):\n"
                for i in left { out += "< \(a[i])\n" }
                if !left.isEmpty && !right.isEmpty { out += "---\n" }
                for i in right { out += "> \(b[i])\n" }
                out += "\n"
            }
        }
        out += blocks.count == 1 ? "1 difference\n" : "\(blocks.count) differences\n"
        return out
    }

    private func info(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.runModal()
    }

    // MARK: - Files changed elsewhere

    private static func stamp(_ url: URL) -> Stamp? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { return nil }
        return Stamp(date: values.contentModificationDate, size: values.fileSize)
    }

    /// When the window comes back (from your editor, say): reload sides that
    /// changed on disk, asking first if you've copied anything into them.
    private func checkChanges() {
        var any = false
        for i in 0..<2 {
            let now = Self.stamp(urls[i])
            guard now != stamps[i] else { continue }
            stamps[i] = now
            if dirty[i] {
                let alert = NSAlert()
                alert.messageText = "“\(urls[i].lastPathComponent)” was changed on disk."
                alert.informativeText = "Reload it? What you've copied into it is lost."
                alert.addButton(withTitle: "Reload")
                alert.addButton(withTitle: "Keep Mine")
                guard alert.runModal() == .alertFirstButtonReturn else { continue }
            }
            guard let new = try? Data(contentsOf: urls[i]) else { continue }
            data[i] = new
            text[i] = TextFile(new)
            saved[i] = text[i]?.lines ?? []
            if text[i] == nil { hex = true }
            any = true
        }
        if any {
            undo.removeAllActions()
            rebuild(near: currentRange?.lowerBound ?? 0)
        }
    }

    /// Testing: runs space-separated commands half a second apart. "shot:PATH"
    /// draws the window into a PNG, "dump" prints the rows, "quit" ends.
    static func runTest(_ script: String) {
        var steps = script.split(separator: " ").map(String.init)
        func next() {
            guard !steps.isEmpty else { return }
            let step = steps.removeFirst()
            if let c = open.first {
                if step.hasPrefix("shot:") {
                    if let view = c.window?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                        view.cacheDisplay(in: view.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: String(step.dropFirst(5))))
                    }
                } else if step == "dump" {
                    for h in c.headers { print("HEADER \(h.frame) '\(h.stringValue)'") }
                    print("SUMMARY \(c.summary.frame) '\(c.summary.stringValue)'")
                    print("DUMP hex=\(c.hex) blocks=\(c.blocks.count) current=\(c.current.map(String.init) ?? "-") dirty=\(c.dirty)")
                    for row in c.rows {
                        print(" \(row.kind)", row.a.map { c.text[0]!.lines[$0] } ?? "~", "|", row.b.map { c.text[1]!.lines[$0] } ?? "~")
                    }
                } else if step == "quit" {
                    c.window?.close()
                    NSApp.terminate(nil)
                } else {
                    c.run(step)
                }
            } else if step == "quit" {
                NSApp.terminate(nil)
            }
            fflush(stdout)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: next)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: next)
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) { checkChanges() }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { undo }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard dirty[0] || dirty[1] else { return true }
        let alert = NSAlert()
        alert.messageText = "Save your changes before closing?"
        alert.informativeText = (0..<2).filter { dirty[$0] }.map { urls[$0].lastPathComponent }.joined(separator: ", ")
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don't Save")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return saveAll()
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }

    func windowWillClose(_ notification: Notification) {
        Self.open.remove(self)
    }

    func windowDidResize(_ notification: Notification) {
        fitBytesPerRow()
        view.frame.size.height = max(CGFloat(rowCount) * view.lineHeight + 8, scroll.contentSize.height)
    }
}

/// Both files, drawn row by row: line numbers, text, and the differences marked.
final class FileCompareView: NSView {
    static let gutter: CGFloat = 14
    weak var controller: FileCompareWindowController?

    private let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    lazy var charWidth: CGFloat = ("M" as NSString).size(withAttributes: [.font: font]).width
    lazy var lineHeight: CGFloat = ceil(font.ascender - font.descender + font.leading) + 3
    /// Horizontal scroll for long lines, shared by both sides.
    private var xOffset: CGFloat = 0

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private var paneWidth: CGFloat { floor((bounds.width - Self.gutter) / 2) }
    private func paneX(_ side: Int) -> CGFloat { side == 0 ? 0 : paneWidth + Self.gutter }

    override func draw(_ dirtyRect: NSRect) {
        guard let c = controller else { return }
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
        let first = max(0, Int(dirtyRect.minY / lineHeight))
        let last = min(c.rowCount, Int(dirtyRect.maxY / lineHeight) + 1)
        let current = c.currentRange
        let digits = max(3, String(max(c.text[0]?.lines.count ?? 0, c.text[1]?.lines.count ?? 0)).count)
        guard first < last else { return }
        for r in first..<last {
            let y = CGFloat(r) * lineHeight
            for side in 0..<2 {
                let pane = NSRect(x: paneX(side), y: y, width: paneWidth, height: lineHeight)
                NSGraphicsContext.saveGraphicsState()
                pane.clip()
                if c.hex { drawHexRow(r, side: side, in: pane) } else { drawTextRow(r, side: side, in: pane, digits: digits) }
                NSGraphicsContext.restoreGraphicsState()
            }
            if let current, current.contains(r) {
                NSColor.controlAccentColor.setFill()
                NSRect(x: paneWidth + 4, y: y, width: Self.gutter - 8, height: lineHeight).fill()
            } else if c.block(containing: r) != nil {
                NSColor.tertiaryLabelColor.setFill()
                NSRect(x: paneWidth + 6, y: y, width: Self.gutter - 12, height: lineHeight).fill()
            }
        }
        // The active side gets a thin accent line down its edge.
        NSColor.controlAccentColor.withAlphaComponent(0.6).setFill()
        NSRect(x: c.side == 0 ? 0 : paneX(1), y: dirtyRect.minY, width: 2, height: dirtyRect.height).fill()
    }

    private func attributes(_ color: NSColor, bold: Bool = false) -> [NSAttributedString.Key: Any] {
        [.font: bold ? NSFont.monospacedSystemFont(ofSize: 12, weight: .bold) : font, .foregroundColor: color]
    }

    private static let changedRow = NSColor.systemOrange.withAlphaComponent(0.13)
    private static let changedText = NSColor.systemRed.withAlphaComponent(0.30)

    private func hatch(_ rect: NSRect) {
        NSColor.quaternaryLabelColor.withAlphaComponent(0.25).setFill()
        rect.fill()
        let path = NSBezierPath()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            path.move(to: NSPoint(x: x, y: rect.maxY))
            path.line(to: NSPoint(x: x + rect.height, y: rect.minY))
            x += 7
        }
        NSColor.quaternaryLabelColor.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    private func drawTextRow(_ r: Int, side: Int, in pane: NSRect, digits: Int) {
        guard let c = controller, c.rows.indices.contains(r), let file = c.text[side] else { return }
        let row = c.rows[r]
        guard let index = row.index(side) else { return hatch(pane) }
        if row.kind != .same { Self.changedRow.setFill(); pane.fill() }
        let numberWidth = CGFloat(digits + 1) * charWidth
        let number = String(index + 1)
        let numberColor: NSColor = row.kind == .same ? .tertiaryLabelColor : .labelColor
        (number as NSString).draw(at: NSPoint(x: pane.minX + numberWidth - CGFloat(number.count + 1) * charWidth, y: pane.minY + 1),
                                  withAttributes: attributes(numberColor, bold: row.kind != .same))
        let textX = pane.minX + numberWidth + 4 - xOffset
        let columns = FileDiff.columns(file.lines[index])
        if row.kind == .changed, let other = row.index(1 - side), let otherFile = c.text[1 - side] {
            let theirs = FileDiff.columns(otherFile.lines[other])
            let spans = side == 0 ? FileDiff.changedSpan(columns, theirs) : FileDiff.changedSpan(theirs, columns)
            let span = side == 0 ? spans.0 : spans.1
            let width = max(CGFloat(span.count), 0.4) * charWidth
            Self.changedText.setFill()
            NSRect(x: textX + CGFloat(span.lowerBound) * charWidth, y: pane.minY, width: width, height: pane.height).fill()
        } else if row.kind != .same {
            Self.changedText.withAlphaComponent(0.15).setFill()
            NSRect(x: textX, y: pane.minY, width: CGFloat(columns.count) * charWidth, height: pane.height).fill()
        }
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: pane.minX + numberWidth + 2, y: pane.minY, width: pane.width - numberWidth - 2, height: pane.height).clip()
        (String(columns) as NSString).draw(at: NSPoint(x: textX, y: pane.minY + 1), withAttributes: attributes(.labelColor))
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawHexRow(_ r: Int, side: Int, in pane: NSRect) {
        guard let c = controller else { return }
        let bpr = c.bytesPerRow
        let data = c.data[side], other = c.data[1 - side]
        let lo = r * bpr
        guard lo < data.count else { return hatch(pane) }
        let odig = max(c.data[0].count, c.data[1].count) > 0xFFFFFF ? 8 : 6
        let hexX = pane.minX + CGFloat(odig + 2) * charWidth
        let asciiX = hexX + CGFloat(bpr * 3 + 1) * charWidth
        var differs = false
        var hexText = "", ascii = ""
        for k in 0..<bpr {
            let offset = lo + k
            guard offset < data.count else { break }
            let byte = data[data.startIndex + offset]
            let theirs = offset < other.count ? other[other.startIndex + offset] : nil
            if byte != theirs {
                differs = true
                Self.changedText.setFill()
                NSRect(x: hexX + CGFloat(k * 3) * charWidth - 1, y: pane.minY, width: 2 * charWidth + 2, height: pane.height).fill()
                NSRect(x: asciiX + CGFloat(k) * charWidth, y: pane.minY, width: charWidth, height: pane.height).fill()
            }
            hexText += String(format: "%02X ", byte)
            ascii.append(byte >= 32 && byte < 127 ? Character(UnicodeScalar(byte)) : "·")
        }
        if differs {
            NSGraphicsContext.saveGraphicsState()
            Self.changedRow.setFill()
            NSRect(x: pane.minX, y: pane.minY, width: hexX - pane.minX - charWidth, height: pane.height).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        let offsetText = String(format: odig == 8 ? "%08X" : "%06X", lo)
        (offsetText as NSString).draw(at: NSPoint(x: pane.minX + 2, y: pane.minY + 1),
                                      withAttributes: attributes(differs ? .labelColor : .tertiaryLabelColor, bold: differs))
        (hexText as NSString).draw(at: NSPoint(x: hexX, y: pane.minY + 1), withAttributes: attributes(.labelColor))
        (ascii as NSString).draw(at: NSPoint(x: asciiX, y: pane.minY + 1), withAttributes: attributes(.secondaryLabelColor))
    }

    // MARK: - Events

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        controller?.clicked(row: Int(point.y / lineHeight), side: point.x < paneWidth + Self.gutter / 2 ? 0 : 1)
    }

    override func scrollWheel(with event: NSEvent) {
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        if abs(dx) > abs(dy) || event.modifierFlags.contains(.shift) {
            let delta = abs(dx) > abs(dy) ? dx : dy
            xOffset = max(0, min(xOffset - delta, 4000))
            needsDisplay = true
        } else {
            super.scrollWheel(with: event)
        }
    }

    /// ⌘S saves here; elsewhere it's Save Layout, which would otherwise win.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
        guard window?.firstResponder === self, flags == .command, event.charactersIgnoringModifiers == "s" else {
            return super.performKeyEquivalent(with: event)
        }
        controller?.run("save")
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard let c = controller else { return }
        switch event.keyCode {
        case 48: return c.run("side")                          // Tab
        case 53: return c.run("close")                         // Esc
        case 125: return scrollBy(rows: 1)                         // ↓
        case 126: return scrollBy(rows: -1)                        // ↑
        case 121, 49: return scrollBy(rows: visibleRows - 2)      // Page Down, Space
        case 116: return scrollBy(rows: -(visibleRows - 2))       // Page Up
        case 115: return c.scrollTo(row: 0, center: false)         // Home
        case 119: return c.scrollTo(row: c.rowCount, center: false) // End
        case 123: xOffset = max(0, xOffset - 8 * charWidth); needsDisplay = true; return   // ←
        case 124: xOffset += 8 * charWidth; needsDisplay = true; return                     // →
        default: break
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "n": c.run("next")
        case "p": c.run("prev")
        case "h": c.run("hex")
        case "r": c.run("report")
        case ">", ".": c.run("toRight")
        case "<", ",": c.run("toLeft")
        case "u": c.run("undo")
        case "s": c.run("save")
        case "e": c.run("edit")
        case "q": c.run("close")
        default: super.keyDown(with: event)
        }
    }

    private var visibleRows: Int { max(1, Int(visibleRect.height / lineHeight)) }

    private func scrollBy(rows: Int) {
        guard let c = controller else { return }
        let top = Int((visibleRect.minY / lineHeight).rounded())
        c.scrollTo(row: max(0, top + rows), center: false)
    }
}
