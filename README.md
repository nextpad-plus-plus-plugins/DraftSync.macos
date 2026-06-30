# DraftSync (macOS)

macOS port of the Windows Notepad++ plugin **DraftSync** by Mohammed Belarrem
(MIT). The original is written in C#/.NET on the NppCSharpPluginPack template;
this is an independent reimplementation of its **feature** in C++/Objective-C++
as a native Nextpad++ (Notepad++ macOS) plugin. The .NET source is *not*
compiled — only its behavior is reproduced.

## What it does

DraftSync auto-saves your unsaved **scratch / untitled tabs** as fun-named plain
text files in a folder you choose, so transient notes survive crashes and ride
along via a synced folder (Google Drive, iCloud Drive, OneDrive, Dropbox — any
folder that syncs). Each scratch tab gets a memorable two-word name like
`fuzzy-lobster.txt` and is mirrored on a short debounce timer as you type.

Notes are plain text. You can open, read, and edit them from any machine, even
without Notepad++.

## How it works

- Open a new tab (`Cmd+N`) and start typing. Once a sync folder is configured,
  DraftSync adopts the scratch tab, assigns it a fun name, and writes its content
  to `<sync folder>/<fun-name>.txt`.
- Edits are saved automatically: a debounce timer fires a few seconds after you
  stop typing (default 3s), and a max-delay timer forces a save even while you
  keep typing (default 10s). Switching tabs and quitting also flush the note.
- The same scratch tab always maps to the **same** file (stable per session), so
  re-saves overwrite the draft instead of spawning duplicates.
- Real, already-saved files are never touched — only scratch/untitled buffers are
  mirrored.

## Menu (Plugins ▸ DraftSync)

| Item | Action |
|------|--------|
| New Synced Note | Name and back up the current unsaved tab now |
| Delete This Note Everywhere | Delete the current note's draft file + metadata |
| Rename This Note | Give the current note a new fun name |
| Open Sync Folder | Reveal the sync folder in Finder |
| Restore All Dismissed Notes | Clear the dismissed list |
| Show Dismissed Notes | List dismissed notes |
| Settings | Configure the sync folder and options |
| About | Version info |

## Settings

`Plugins ▸ DraftSync ▸ Settings` — stored in
`~/Library/Application Support/Nextpad++/plugins/Config/DraftSync/DraftSync.ini`
(same `[DraftSync]` keys as the Windows version):

| Setting | Default | Description |
|---------|---------|-------------|
| `SyncFolder` | *(required)* | Path to your shared sync folder |
| `MachineId` | auto | `<computer name>-<4 hex>` (editable) |
| `FileExtension` | `.txt` | Extension for new notes (`.txt`, `.md`, …) |
| `AutoSaveDelaySec` | `3` | Seconds of inactivity before auto-save |
| `MaxAutoSaveDelaySec` | `10` | Force-save after this many seconds while typing |
| `PollIntervalSec` | `5` | Folder poll interval (retained for parity) |
| `StartupDelaySec` | `5` | Startup delay (retained for parity) |
| `OpenRemoteTabsAutomatically` | `true` | Auto-open remote notes (see limitations) |

## Differences from the Windows version (host limitations)

The macOS Nextpad++ host doesn't expose every notification/message the Windows
plugin relies on. No host changes were made; the port focuses on the
locally-reachable half of the feature (the scratch-tab mirror / crash survival)
and degrades the cross-machine half gracefully:

1. **No `NPPN_FILEOPENED` / `NPPN_FILEBEFORECLOSE`** are delivered to plugins, so
   the Windows "intercept Ctrl+N to auto-create a synced note" and the custom
   close dialog (Dismiss / Delete Everywhere / Cancel) are replaced by explicit
   menu commands, and scratch tabs are mirrored on a timer rather than at
   create/close time.
2. **Only the *current* untitled buffer is reachable.** `NPPM_GETOPENFILENAMES`
   skips untitled tabs and there is no host message to read the text of a
   non-current buffer, so DraftSync mirrors the active scratch tab (which it does
   on every edit and tab switch) rather than enumerating background scratch tabs.
3. **The host doesn't implement `NPPM_SAVECURRENTFILEAS` / `NPPM_RELOADFILE` /
   `NPPM_ACTIVATEDOC`.** The Windows design converts a scratch tab into a real
   saved file; this port deliberately keeps the buffer untitled and maintains an
   independent mirror file (it never touches saved files). Auto-**opening** notes
   created on other machines is therefore out of scope on macOS; the folder
   watcher / `OpenRemoteTabsAutomatically` setting is kept for config parity.

Everything else — the fun-name generator (the same 200×200 word lists), the
debounce cadence, the per-note `.draftsync/<name>.meta.json` metadata, the
hidden `.draftsync` folder, the 1 MB note cap, and the settings keys — matches
the original.

## Building

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j
```

Produces a universal (`arm64;x86_64`) `DraftSync.dylib`. Install it to
`~/Library/Application Support/Nextpad++/plugins/DraftSync/DraftSync.dylib`
(or run `cmake --install build`) and restart Nextpad++.

## License

MIT — see [LICENSE](LICENSE). Original © 2026 Mohammed Belarrem.
