# Files

A dual-lister file manager in the style of Directory Opus Magellan. See
[DESIGN.md](DESIGN.md) for the full plan. This is **v0.1**.

```sh
./scripts/install.sh            # build and install to ~/Applications
./scripts/install.sh --no-install
```

To see system folders without per-folder permission prompts, add Files.app under
System Settings → Privacy & Security → **Full Disk Access**.

## How it works

The window holds two listers. Whichever one you last clicked or tabbed into is
**SOURCE** (blue badge) and the other is **DEST** (orange badge). Commands act on
the SOURCE selection, and F5/F6 copy or move it into DEST.

## Keys

| Key | Action |
|---|---|
| Return, ⌘↓, double-click | Open: enter a folder, or open a file with its default app |
| ⌫, ⌘↑, ⌥↑ | Parent folder (keeps the folder you came from selected) |
| ⌥← / ⌥→, ⌘[ / ⌘] | Back / forward |
| Tab | Switch to the other lister |
| ⌘L, ⇧⌘G | Edit the path (`~`, relative paths, Tab completion, Esc cancels) |
| ⌘H, ⇧⌘. | Show/hide hidden files, everywhere |
| F2 | Rename inline (Esc cancels) |
| F4 | Open a terminal here (`defaults write org.mmga.Files terminalApp Ghostty`) |
| F5 / F6 | Copy / move SOURCE selection → DEST |
| F7, ⇧⌘N | New folder |
| F8, ⌦, ⌘⌫ | Move to Trash (Finder's Put Back still works) |
| ⇧F8, ⇧⌦ | Delete permanently (asks first) |
| ⌘X / ⌘C / ⌘V | Cut / copy / paste files (interoperates with Finder) |
| ⌥⌘C | Copy the full path(s) as text |
| ⌘U | Swap the two listers' folders |
| ⌘= | Show SOURCE's folder in DEST |
| ⇧⌘H / ⇧⌘/ | Home / root |
| Middle-click a folder | Open it in DEST |
| Type a name | Jump to that file (type-select) |

F-keys need macOS's *"Use F1, F2, etc. keys as standard function keys"* setting
(Keyboard → Keyboard Shortcuts → Function Keys), or hold fn.

## Notes

- **Copies** use `copyfile(3)` with cloning, so copies within an APFS volume are
  instant. Symlinks are copied as links (like `cp -a`). Copies run in the
  background with progress and Cancel, and each existing target gets a
  Replace / Keep Both / Skip / Cancel prompt with "Apply to all".
- **Drag and drop** follows Finder rules: it moves within a volume and copies
  across volumes. Hold ⌥ to force a copy or ⌘ to force a move.
- **Navigation** keeps logical paths, like a shell. `/tmp` stays `/tmp`; it isn't
  rewritten to `/private/tmp`.
- **No `.DS_Store` files are ever written.**
