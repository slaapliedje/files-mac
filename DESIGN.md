# File manager: design

Modelled on **Directory Opus 5 Magellan**, with the Finder pain points fixed as
baseline behaviour rather than options.

## Core model (from Magellan)

- **Listers.** Each lister is a directory view. A lister can be its own window or
  one of two panes in a dual-lister window.
- **SOURCE / DEST.** Every lister is SOURCE, DEST or OFF, shown in its title bar.
  Clicking a lister makes it SOURCE, and the previous SOURCE becomes DEST.
  Operations always mean "the selection in SOURCE, applied to DEST". Space or Tab
  swaps the two.
- **Button bank.** A docked grid of buttons: Copy, Move, Rename, Delete, MakeDir,
  Archive, Compare, plus anything you define. Left-click and right-click can run
  different commands, as in Opus.
- **Commands.** Each button, hotkey or menu entry is a command line with
  placeholders:
  `{f}` selected paths (one run per file), `{F}` all selected paths in one run,
  `{s}` source dir, `{d}` dest dir, `{o}` name without path, `{Rs:prompt}` ask the
  user for a string.
  Built-ins (`Copy`, `Move`, …) and shell commands use the same syntax.
- **Filetypes.** Match by extension, UTI, or magic bytes / glob. Each filetype
  has its own actions for double-click, middle-click and drop, plus a context
  submenu.
- **Plain-text config.** Buttons, hotkeys, filetypes and the toolbar live in
  `~/.config/mmga-files/config.toml`. Changes apply live when you save. There's
  no settings maze.

## Finder fixes (non-negotiable defaults)

| Problem | Fix |
|---|---|
| No real path bar | Breadcrumbs you can click or type into (paste a path, `~`, tab completion), and ⌘L to focus |
| Cut/paste, Enter | ⌘X/⌘V moves files; Enter opens; F2 renames; Delete trashes; ⇧Delete deletes permanently after confirming |
| Hidden files, `/` | One global hidden-files toggle (⌘H), `/` and `/usr` reachable like any other folder, and view settings are global rather than per folder |
| Speed | `getattrlistbulk` directory reads, a lazily populated AppKit `NSTableView`, FSEvents live refresh, and no `.DS_Store` writing |
| Terminal | F4 toggles an embedded terminal pane (SwiftTerm) that follows the SOURCE lister and vice versa; ⇧F4 opens your terminal app at `{s}` |
| Middle-click | Opens a folder in a new lister, and works alongside [primary-selection](../primary-selection/) |

## Tech

- Swift + **AppKit** (not SwiftUI). We need precise keyboard handling,
  virtualized tables with 100k+ rows, and custom drag/drop.
- File ops run in a queued background job manager with progress, cancel, and
  "skip / overwrite / rename / apply to all" conflict prompts.
- Trash goes through `FileManager.trashItem`, so Finder's Put Back still works.

## Milestones

1. ✅ **v0.1.** A single window with two listers, SOURCE/DEST, the path bar,
   keyboard nav, hidden-files toggle, Enter/F2/Delete/⌘X/⌘V, and Copy/Move/
   Delete/MakeDir with a progress queue.
2. ✅ **v0.2.** The button bank, the config file and the command placeholder
   engine. Terminal-here and the embedded terminal.
3. ✅ **v0.3.** Filetypes and actions, multiple lister windows, saved layouts, and
   quick filter/select-by-pattern.
4. ✅ **v0.4.** Archive browsing as folders (read-only, libarchive).
5. ✅ **v0.5.** Compare (colour and select differences) and a recursive Sync
   window (update / mirror / two-way) with an editable preview.
6. ✅ **v0.6.** SFTP listers over the system `ssh -s sftp` (your config, keys
   and agent), with uploads and downloads in the job queue and edit
   write-back.
7. ✅ **v0.7.** NAS and network: SMB/AFP/NFS mounting through NetFS, Bonjour
   discovery, Volumes and Eject, cloud-folder download state (Synology Drive
   and others), and permanent delete on shares (aware of `#recycle`).
8. ✅ **v0.8.** Terminal pane for AI work, after iTerm2: tabs; Claude Code
   status per tab (working / needs you / done) from its output or, if you
   install them, Claude Code hooks reporting over a socket; notifications,
   Dock badge; Ask Claude with the selection as @-references; ⌘-click paths
   and links; dropped files typed as paths; Shift-Return newlines; zsh/bash
   prompt marks (OSC 133) for prompt jumping and copying the last output.
9. ✅ **v0.9.** Parity with Files for the Atari: a side-by-side file compare
   window (text lined up line by line, or hex; copy differences across,
   undo, save with the old version in the Trash, Edit in your text editor,
   report), and Opus-style SOURCE/DEST that only the badge, the header or
   Tab swap.
10. **Next.** Synology DSM API: browse and restore from the recycle bin, share
   links, and server-side copy/move.
11. **Later.** Sync to and from servers, icon view, and an optional "set as
   default folder handler".

## Decisions

- **Terminal signals.** SwiftTerm parses output on a background thread and
  offers `observeOscEvents` to watch OSC sequences without changing how it
  handles them; Files uses that for OSC 9/777/99/133 and overrides `bell`.
  Claude is spotted by the foreground process group of each tab's pty.
- **Hooks only on request.** Files never edits `~/.claude/settings.json` by
  itself. The installer merges its hooks in, backs the file up, and removes
  only its own entries.

- v0.1 is list (name-mode) only. Icon listers can come later.
