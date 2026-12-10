# Files

A dual-lister file manager in the style of Directory Opus Magellan. See
[DESIGN.md](DESIGN.md) for the full plan. This is **v0.9**. It keeps feature parity with
[Files for the Atari](https://github.com/slaapliedje/atari-files).

```sh
./scripts/install.sh            # build and install to ~/Applications
./scripts/install.sh --no-install
```

To see system folders without per-folder permission prompts, add Files.app under
System Settings → Privacy & Security → **Full Disk Access**.

## How it works

Every lister has a badge: **SOURCE** (blue), **DEST** (orange) or **OFF**.
Buttons and F-keys act on the SOURCE selection, and F5/F6 copy or move it into
DEST. As in Opus, only **clicking the badge** (or the empty part of a lister's
header) or **Tab** swaps SOURCE and DEST. You can browse, scroll and select in
DEST and it stays DEST. Menu commands and keys such as ⌫ act on the lister
you're typing in. Opening a file makes its lister SOURCE, and so does clicking
into an OFF lister.

As in Opus, this works **across windows**. Open a single-lister window (⌥⌘N)
and click into it: it becomes SOURCE, your main window's SOURCE becomes DEST,
and F5 copies between the two windows. ⌘N opens another dual-lister window.

The open windows, their folders and whether their terminal is open are saved
continuously and restored at launch. **Layouts → Save Layout…** (⌘S) stores the
current window set under a name, and ⌥⌘1…9 brings one back. These are Opus
"environments".

## Configuration

Buttons, hotkeys and general settings live in
**`~/.config/mmga-files/config.toml`**. The file is written with commented
defaults on first launch, and saving it applies the changes immediately
(Commands → Edit Config…, ⌘,). If the file has a mistake, Files reports the line
and keeps the previous settings.

```toml
[[button]]
label = "Edit"
command = "${EDITOR:-vi} {F}"   # shell command; paths get quoted for you
run = "terminal"                # background | output | terminal | external
key = "F3"
right = "code {F}"              # right-click command
```

Placeholders: `{f}` each selected path (runs once per file), `{F}` all selected
paths, `{o}`/`{O}` the same as names only, `{s}` SOURCE folder, `{d}` DEST folder,
`{Rs:Prompt:default}` ask for a value. Built-ins like `Copy`, `Move`, `Select *.jpg`
and `Go ~/src` are listed at the top of the config file. Shell commands run in
`$SHELL -l -c` from the SOURCE folder, so your Homebrew `PATH` applies.

Every button and hotkey also shows up in the **Commands** menu, which is how
their keys work anywhere in the window.

## Filetypes

`[[filetype]]` entries in the config decide what happens to matching files. A
filetype matches on any of:
- a name glob (`match = ["*.tar.gz", "Makefile"]`),
- a UTI (`uti = "public.image"`, which also covers its subtypes), or
- magic bytes (`magic = "504B0304"`, so a zip still works with the wrong
  extension).

The first matching filetype wins. Each can set:
- `open` for double-click/Return,
- `middle` for middle-click, and
- `drop` for files dropped onto a matching file, where `{F}` is the dropped files
  and `{t}` is the file they were dropped on.

`[[action]]` entries add context-menu items for a filetype. The defaults cover:

| Filetype | Middle-click | Context menu |
|---|---|---|
| Text and source files | open in `$EDITOR` in the terminal pane | edit, line count |
| Zip and tarballs | extract into DEST | extract here or to DEST, list contents |
| Images | — | convert to JPEG into DEST, image info |

The context menu also has **Open With** (every app that can open the
selection), **Quick Look** and **View**, which opens the files in
[View](https://github.com/slaapliedje/view-mac), a separate MultiView-style
viewer app that goes with Files. The View button (⇧F3, ⌥⌘Y) does the same, and
right-clicking it shows Properties. To make View what double-click does for a
kind of file, give its filetype `open = "View"`.

## Archives as folders

Return or double-click on an archive goes inside it, as if it were a folder. The
path bar shows a path like `~/Downloads/src.tar.gz/src/lib`, and you can type or
paste paths of that form too. Supported formats are zip/jar/cbz, tar with gzip,
bzip2, xz, zstd or lzma, 7z, rar/cbr, iso, xar/pkg, cpio, cab, deb/rpm/ar, and
LHA/LZH.

Archives are **read-only**:
- **Copying out:** F5, Copy As and drag-out extract, with progress, Cancel and the
  usual conflict prompts.
- **Using entries:** Open, Quick Look, View, Open With, ⌘C and shell commands work on
  extracted copies in `~/Library/Caches/org.mmga.Files`. That cache is cleared at
  launch, and edits to those copies are *not* written back into the archive.
- **Writing:** move, rename, delete, new folder and paste inside an archive are
  refused with a message.

Extraction is hardened. Entries with `..` or absolute paths can't escape the
destination, and a symlink inside the archive can't be used to write outside
it. Encrypted entries aren't supported yet.

Turn this off with `archives_as_folders = false`. Middle-click on an archive
still runs its filetype's `middle` command, which by default extracts into DEST.

Dropping promised files (from Mail, Photos, browsers) into a lister now works
too.

## Compare and sync

**Compare** (F9) on two selected files (both in SOURCE, or one in SOURCE and
one in DEST) opens them side by side; see *Comparing files* below. Otherwise it
checks SOURCE against DEST by name, size and date, and colours both listers
until they next reload:

| Colour | Meaning |
|---|---|
| green | only in this lister |
| blue | newer here |
| orange | older here |
| red | different, but same date (or a file on one side, a folder on the other) |
| grey | the same; folders count as the same only if everything inside matches |

It also selects what's new or newer on each side. F5 then copies the difference
across, and Tab followed by F5 copies the other way. Dates within 2 seconds count as equal, which
covers FAT and SMB rounding.

**Sync** (⇧F9, or right-click Compare) opens a window comparing the two folders
recursively and listing what it would do:
- **Update DEST**: copy new and newer items to DEST, and never delete anything.
- **Mirror to DEST**: make DEST match SOURCE. Items only in DEST go to the
  Trash.
- **Two-way**: copy new items both ways, and the newer copy wins.

Nothing happens until you press **Sync** (⌘Return). Before that you can change
any row: select rows, then press → / ← to copy that way, ⌫ to trash the DEST
copy, or Space to skip. You can also right-click. Same-date-but-different files
and file-vs-folder clashes are flagged in red and skipped until you decide.
Other options:
- **Compare contents** reads equal-sized files byte by byte.
- **Exclude** takes globs such as `.DS_Store; node_modules; *.o`.

Each file is copied next to its target and then renamed over it, so an
interrupted sync never leaves a half-written file. Dates are preserved, so
syncing again finds nothing to do. Sync asks first before trashing anything or
replacing a newer file with an older one.

### Comparing files

Text files are compared line by line with the lines lined up, as in Total
Commander's Compare. A changed line has its line number in bold and the part
that differs marked in red; a line that's only in one file faces a hatched gap.
Anything else (or **Hex**) is shown as hex and text, 16 bytes a row (8 in a
narrow window), with each differing byte marked. The bar between the two sides
marks the rows that differ and, in the accent colour, the current difference.
Identical files just say so.

| Button | Key | |
|---|---|---|
| First / Prev / Next / Last | P / N | Go to a difference |
| ◀ Copy / Copy ▶ | < / > | Copy the current difference to the left / right file |
| Undo | U, ⌘Z | Undo the last copy (⇧⌘Z redoes) |
| Save | S, ⌘S | Save the changed files, with their own line ends and encoding. The old versions go to the Trash |
| Edit | E | Open the active file in your text editor (the app set to open plain text files) |
| Hex / Text | H | Switch views |
| Report | R | Save the differences as a text file |
| | Tab | Make the other side active (or click it) |
| | Esc, Q | Close (asks to save) |

Copying works on text files, in the text view. When you come back from your
editor, a file that changed on disk is reloaded; if you'd copied anything into
it, Files asks first. Arrows, Page Up/Down and Home/End scroll; ← → or a
sideways swipe scroll long lines. From a terminal, `open -na Files --args --compare A B`
opens just a compare window.

## NAS, network shares and cloud folders

**SMB, AFP and NFS shares.** Type `smb://nas.local/photo` into ⌘K or any path
bar. Files mounts it through macOS, using the system login dialog and Keychain,
then opens it. `smb://nas.local` on its own lets you pick a share, and a deeper
path such as `smb://nas.local/photo/2024` opens that folder. If the share is
already mounted, Files just goes there.

**Discovery.** The ⌘K list includes servers advertised on your network. A
Synology shows up as `smb://<name>.local`, or as `sftp://` if SSH is enabled in
DSM. Typing just the NAS's name connects over SMB when that's all it offers.

**Go → Volumes** lists mounted disks and shares. **Go → Eject** (⌘E) unmounts
SOURCE's volume, moving any listers inside it out first.

**Deleting on a share.** Network shares have no Trash, so F8 offers to delete
permanently instead. If the share has a `#recycle` folder, the message says
so, because Synology keeps a copy there when its recycle bin is enabled.

**Cloud folders** (Synology Drive, iCloud Drive, Dropbox, …) are under
**Go → Cloud Storage**. Files that are only in the cloud show ☁︎ in the Size
column, and ↓ while they download. Right-click for **Download Now** or
**Remove Download**, which frees the space but keeps the file in the cloud.
Opening a cloud-only file downloads it first, as in Finder.

## SFTP listers

**Go → Connect to Server…** (⌘K) opens a remote folder in the SOURCE lister.
The box suggests recent servers and the `Host` names in `~/.ssh/config`. You can
also type a location into any path bar (⌘L):

    myserver:                 home folder on a ~/.ssh/config alias
    me@host:/var/log          scp style
    sftp://me@host:2222/srv   a URL, for a port that isn't in your ssh config

Files runs your own `/usr/bin/ssh` (`ssh -s sftp`, as sshfs does), so ssh
config aliases, keys, the agent, ProxyJump, ControlMaster and known_hosts all
work exactly as in a terminal. Passwords, passphrases, one-time codes and
"unknown host key" questions come up as dialogs. One connection per server is
shared by every lister and job, and it's reopened if it drops. Remote listers
come back at launch like any other.

In a remote lister:
- **F5 / F6 and drag and drop** upload and download with progress and Cancel.
  Copying between two remote listers goes through a local temporary folder, and
  moving within one server is a rename. Paste (⌘V) uploads files copied
  elsewhere.
- **Return / double-click, Quick Look, ⌘C and commands** work on a downloaded
  copy. **Saving that copy uploads it back.** That covers an editor opened with
  Return, and F3 with `$EDITOR` in the terminal pane. The upload goes to a temp
  name that's then renamed over the original. If the file changed on the server
  since you opened it, you're asked before it's overwritten.
- **F2, F7 and F8** rename, make folders and delete on the server. Remote files
  can't go to the Trash, so F8 asks and then deletes permanently.
- **Typed paths** (`/etc`, `../x`, `~/src`) resolve on the server. Use Go →
  Home (⇧⌘H) or a `file://` URL to get back to the Mac.
- **⇧F4** opens `ssh -t` in your terminal app, already `cd`'d to the folder.
- **In commands**, `{s}` and `{d}` become `user@host:/path`, so something like
  `rsync -av {F} {d}` works when DEST is remote. `{f}`/`{F}` are local copies.
  ⌥⌘C copies paths in the same scp style.

Not yet supported: Sync to or from a server (use Compare, then F5), Open With,
and following the embedded terminal into a server. To use a different ssh,
such as Homebrew's, set `MMGA_FILES_SSH` to its path.

## Properties

Right-click → **Properties…** (⌥Return) adds up the selection, or the current
folder if nothing is selected. Totals update while it scans, and closing the
window stops it. It shows the size, the space used on disk, how many files and
folders there are, dates, permissions and owner, and free space on the volume.

Like `du -x`, it counts hard links once, doesn't follow symlinks and stays on
one volume. Hidden files always count. Anything it couldn't read is listed
under "Not counted".

In cloud folders the scan **never triggers a download**. Files that aren't
downloaded count towards Size but not On disk. Folders that aren't downloaded
can't be counted, because their contents aren't known yet, and the window says
how many there were. Servers and archives show Size only.

## Embedded terminal

F4 (or ⌃\`) toggles a terminal pane under the listers, running your login
shell. While the shell is sitting at its prompt:
- changing folder in the SOURCE lister types a `cd` for you, and
- a `cd` typed in the shell moves the SOURCE lister.

Turn this off with `terminal_follows = false`. When the terminal has focus,
F-keys and ⌃-combos go to the program running in it (mc, htop and so on), not to
Files. The exception is the key that toggles the pane.

The pane has **tabs**: ⌘T opens one, ⇧⌘W closes it, ⇧⌘] / ⇧⌘[ switch,
middle-click a tab to close it. Everything below is in the **Terminal** menu.

### Working with Claude Code

- **Status in the tab.** A tab running Claude Code shows whether it's
  working (◐), needs you (● with the question in the tooltip) or is done (✓).
- **Alerts.** When a tab needs you and you're not looking at it (another app is
  in front, or another tab is selected), Files posts a notification, badges the
  Dock icon and bounces it. Clicking the notification brings up that tab. This
  works for anything that rings the bell or sends OSC 9, 777 or 99
  notifications, not only Claude. Progress reports (OSC 9;4) show as a bar.
- **Exact status.** Out of the box Files reads Claude's state from its output.
  **Terminal → Claude Code Integration…** adds hooks to
  `~/.claude/settings.json` (backed up first, your other settings kept) so
  Claude reports working, waiting and done exactly, as iTerm2's integration
  does. The same menu item removes them. The hooks run Files with
  `--claude-hook`, which does nothing outside Files' terminal.
- **Ask Claude (⇧⌘A, or right-click → Ask Claude).** Types the selected files
  as `@`-references into the tab where Claude is running, or starts
  `claude` in SOURCE's folder first (`claude_command` in the config).
- **Drag files** from a lister (or Finder) into the terminal to type their
  quoted paths.
- **⌘-click a path** that Claude or a compiler printed (`src/main.swift:42`
  included) to open it in View and select it in SOURCE; folders open in
  SOURCE. ⌘-click a link to open it in the browser.
- **Shift-Return** starts a new line in Claude's prompt.
- **Prompt marks.** Files adds iTerm2/VS Code style shell integration for zsh
  and bash (your own startup files still run first), so ⌥⌘↑ / ⌥⌘↓ jump between
  prompts and ⇧⌥⌘C copies the output of the last command. Turn it off with
  `shell_integration = false`. Option acts as Meta; `option_as_meta = false`
  makes it type special characters instead.

## Keys

| Key | Action |
|---|---|
| Return, ⌘↓, double-click | Open: enter a folder, or open a file with its default app |
| ⌫, ⌘↑, ⌥↑ | Parent folder (keeps the folder you came from selected) |
| ⌥← / ⌥→, ⌘[ / ⌘] | Back / forward |
| Tab | Switch to the other lister and make it SOURCE |
| ⌘L, ⇧⌘G | Edit the path (`~`, relative paths, Tab completion, Esc cancels) |
| ⌘H, ⇧⌘. | Show/hide hidden files, everywhere |
| F2 | Rename inline (Esc cancels) |
| F3 | Edit selected files with `$EDITOR` in the terminal pane |
| ⇧F3, ⌥⌘Y | View the selected files in View (archive entries and remote files too) |
| F4, ⌃\` | Toggle the embedded terminal |
| ⌘T, ⇧⌘W, ⇧⌘] / ⇧⌘[ | New terminal tab, close it, next / previous tab |
| ⇧⌘A | Ask Claude about the selection (in the terminal pane) |
| ⌥⌘↑ / ⌥⌘↓, ⇧⌥⌘C | Previous / next prompt, copy the last command's output |
| ⇧F4 | Open the external terminal here (`[general] terminal` in the config) |
| F5 / F6 | Copy / move SOURCE selection → DEST (right-click the button for Copy As / Move As) |
| F7, ⇧⌘N | New folder |
| F8, ⌦, ⌘⌫ | Move to Trash (Finder's Put Back still works) |
| ⇧F8, ⇧⌦ | Delete permanently (asks first) |
| ⇧⌘S | Select by glob (`*.jpg; *.png`); right-click the button to deselect |
| ⌘I | Invert selection |
| ⌘F | Quick filter: type text or a glob, Return goes back to the list, Esc clears |
| Space, ⌘Y | Quick Look (arrow keys keep moving through the list) |
| ⌘N / ⌥⌘N | New dual-lister / single-lister window |
| ⌘S, ⌥⌘1…9 | Save layout / load layout |
| ⌘X / ⌘C / ⌘V | Cut / copy / paste files (interoperates with Finder) |
| ⌥Return, right-click → Properties… | Size, contents, dates and permissions of the selection (or the folder, if nothing's selected) |
| ⌥⌘C | Copy the full path(s) as text |
| F9 / ⇧F9 | Compare SOURCE and DEST (or two selected files) / open the Sync window |
| ⌘K | Connect to a server: `smb://`, `afp://`, `nfs://` or SFTP |
| ⌘E | Eject SOURCE's volume |
| ⌘U | Swap the two listers' folders |
| ⌘= | Show SOURCE's folder in DEST |
| ⇧⌘H / ⇧⌘/ | Home / root |
| Middle-click a folder | Open it in DEST |
| Middle-click a file | Its filetype's `middle` command (default: open) |
| Type a name | Jump to that file (type-select) |

Keys in the F-key and ⌘U/⌘=/⇧⌘S/⌘I rows come from the default config, so you
can rebind them. F-keys need macOS's *"Use F1, F2, etc. keys as standard function keys"* setting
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

## License

Files is free software under the GNU General Public License, version 3 or
later; see [LICENSE](LICENSE). It uses
[SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) (MIT) for the terminal
pane.
