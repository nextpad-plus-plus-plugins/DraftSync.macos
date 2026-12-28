# DsyProbe — in-app test package for DraftSync.macos

## Run (orchestrator only)

1. Install the plugin: `cmake --install build-rel` (dylib only).
2. Seed `plugins/Config/DraftSync/DraftSync.ini` — ⚠ the ini lives in a
   `DraftSync` SUBFOLDER of Config (resolveConfigPaths), not Config itself:
   ```ini
   [DraftSync]
   SyncFolder=/tmp/claude-502/g08f-probe/dsy-sync
   MachineId=probe-mac
   FileExtension=.txt
   AutoSaveDelaySec=1
   MaxAutoSaveDelaySec=3
   PollIntervalSec=1
   StartupDelaySec=0
   OpenRemoteTabsAutomatically=false
   ```
   and `mkdir -p` + EMPTY the sync folder. Without a valid folder the plugin
   shows a Windows-parity modal at startup ("sync folder not found…",
   upstream Main.cs:204) and stays dormant.
3. Install `probe/DsyProbe.dylib` to `plugins/DsyProbe/DsyProbe.dylib`.
4. Launch with a keeper tab; wait for
   `/tmp/claude-502/g08f-probe/dsy-probe-done` (~12 s), read `dsy-probe.log`.

Self-driving: FILE_NEW scratch tab → SCI_SETTEXT → debounced mirror appears
in the sync folder (fun-name `<adjective>-<noun>.txt`) → append → same file
updated → closes its tab.

## Expected PASS list (7) — validated 2026-12-28, ALL PASS

- sync folder starts empty
- menu 'New Synced Note' present
- menu 'Open Sync Folder' present
- one mirror file appeared (e.g. solar-condor.txt)
- mirror content matches the scratch text
- edit mirrored into the same file
- still exactly one mirror file

RESULT: ALL PASS

## Cleanup

Remove `plugins/DsyProbe/`, `/tmp/claude-502/g08f-probe/dsy-*`, and the
seeded `plugins/Config/DraftSync/` folder (the plugin writes its ini + note
map + machine id there at shutdown).

## Manual checks for the visual pass

Settings dialog (NSOpenPanel folder picker), New Synced Note, Rename/Delete
note flows, Show Dismissed Notes, About, the unconfigured-startup alert.
