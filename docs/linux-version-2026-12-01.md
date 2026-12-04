# Prunr for Linux

**Date:** 2026-12-01
**Status:** decided, parked (Merlin 2026-12-04: Omarchy plugin, plan only, Linux not a current focus)

## Problem

Prunr answers "what grew on my disk" only on macOS. Merlin now works on Omarchy (Arch + Hyprland) and has no Prunr there. Linux has plenty of disk analyzers (Baobab, QDirStat, Filelight, ncdu, gdu) but none watches the disk in the background and tells you what grew since last week. The closest are manual snapshot tools: dwatch (CLI, JSON snapshots), Delta (Tauri, manual snapshot compare), btdu `--compare` (btrfs only). That gap is Prunr's angle on Linux too.

## Decisions (Merlin, 2026-12-01)

- Audience: Merlin on Omarchy first (dogfood), public later.
- Surface: tray icon + small window, like the Mac app.
- Packaging: AUR first.
- UI ships as an Omarchy 4 shell plugin: bar-widget + QML panel over the CLI and timer (Merlin, 2026-12-04). Replaces the Waybar module and the separate window toolkit.
- Price: free / open source on Linux.

## Solution

One shared Swift core, two shells.

- **PrunrCore** (new SwiftPM package in the repo): models, GRDB store, scanner, baseline/delta, episodes, categorisation. Builds and tests on macOS and Linux. Swift 6.3.3 is already on the dev box, so core tests run there without the Mac queue. The Mac app consumes it as a local package with no behavior change.
- **Platform seam** inside PrunrCore: path rules (macOS vs Linux table), disk space (`statvfs` on Linux), file dates (`statx` birthtime), logging shim (os.Logger on Mac, stderr/journald on Linux). The live watcher stays Mac-only at first.
- **Linux shell**:
  - `prunr` CLI: `scan`, `growth` (the growth sentence and rows), `--json` for every read command. This JSON is the contract for every Linux UI.
  - systemd user service + timer for background scans (`Nice=`, `IOSchedulingClass=idle`).
  - Omarchy shell plugin (manifest.json + QML, id outside the reserved `omarchy.*` namespace): a bar-widget with this week's growth, and a panel with the core screen (rows, drill-down). Both read `prunr growth --json`.
- Binary built with `--static-swift-stdlib` on the box so it runs on Arch without a Swift install.

## Out of scope

- Live file watching on Linux (inotify over all of home is costly, fanotify needs root). Timer scans first; revisit after dogfooding.
- UI for desktops other than Omarchy (KDE/GNOME tray or window), public phase.
- Flatpak, Snap, AppImage, deb/rpm.
- Auto-update (AUR handles it).
- Clean-up actions (delete, trash) on Linux.
- Any Mac UI change.

## Slices

### s1: Shared core builds and tests on Linux
- **outcome:** `swift build && swift test` for PrunrCore pass on the dev box; the Mac app builds on the same core and its tests stay green.
- **depends_on:** none
- **likely_files:** new `Package.swift`, `PrunrCore/` (moved from `Prunr/Models`, `Prunr/Database`, core `Prunr/Services`), `Prunr/Extensions/Logger+Prunr.swift`, `Prunr/Services/FileScanner.swift`, `Prunr/Services/DiskSpaceService.swift`, `Prunr/Models/GrowthCategory.swift` (split colors/SF Symbols out to the app), `project.yml`, `LocalPackages/GRDB.swift`
- **acceptance:**
  - [ ] Box: `swift build` and `swift test` for PrunrCore green
  - [ ] Mac: `mac-queue add . <ref> test Prunr` green, no test deleted
  - [ ] No SwiftUI/AppKit/OSLog import left in PrunrCore
  - [ ] Mac app behavior unchanged (same DB, same rows on Merlin's Mac)

### s2: `prunr` CLI answers "what grew" on Linux
- **outcome:** On Omarchy, `prunr scan` indexes home into `~/.local/share/prunr/`, and a second scan days later makes `prunr growth` print the growth sentence and rows (`--json` too).
- **depends_on:** s1
- **likely_files:** new `PrunrLinux/` executable target, `Package.swift`
- **acceptance:**
  - [ ] Static binary built on the box runs on Omarchy with no Swift installed
  - [ ] Box test: fixture tree, scan, add 1 GB, rescan, growth shows +1 GB in the right row
  - [ ] Unreadable folders are reported as skipped, never as shrink

### s3: Linux path rules
- **outcome:** Growth is grouped into Linux-meaningful rows: dev tool caches (cargo, npm, pnpm, go, pip, uv, gradle, ~/.cache/<tool>), Flatpak apps (~/.var/app, /var/lib/flatpak), Docker, Steam (~/.local/share/Steam), Trash (~/.local/share/Trash), pacman and AUR helper caches (yay, paru), journal logs, Downloads.
- **depends_on:** s1
- **likely_files:** `PrunrCore/Rules/LinuxRules.swift`, `UnitRules*`, `TrackedPath.swift`, rule tests
- **acceptance:**
  - [ ] Table tests: each Linux path maps to the expected row and name
  - [ ] Mac rule tests unchanged and green

### s4: Background scans
- **outcome:** Prunr scans daily at idle priority without Merlin doing anything; `prunr growth` is always fresh.
- **depends_on:** s2
- **likely_files:** `packaging/linux/prunr-scan.service`, `prunr-scan.timer`, `prunr install-service`
- **acceptance:**
  - [ ] `systemctl --user list-timers` shows it; a run logs to the journal
  - [ ] A full scan of Merlin's home stays at idle CPU/IO priority

### s5: Omarchy bar-widget plugin
- **outcome:** Omarchy's top bar shows Prunr's icon with this week's growth; hover shows the sentence; click opens the panel (or `prunr growth` in a floating terminal until s6 lands).
- **depends_on:** s2
- **likely_files:** `packaging/omarchy-plugin/manifest.json`, bar-widget QML
- **acceptance:**
  - [ ] `omarchy plugin validate` passes
  - [ ] Widget text and tooltip match `prunr growth --json`
  - [ ] Merlin sees it in his bar (his check)

### s6: Core screen panel (plugin)
- **outcome:** Clicking the bar widget opens a Prunr panel listing what grew, with drill-down into a row.
- **depends_on:** s2, s5 (s3 for useful rows)
- **likely_files:** panel QML in the same plugin
- **acceptance:**
  - [ ] Opens in under 1 s from the bar click
  - [ ] Rows and drill-down match `prunr growth --json`
  - [ ] Mockup approved by Merlin before build (UI rule)

### s7: AUR package
- **outcome:** `yay -S prunr` installs the binary and the systemd units; the plugin installs with `omarchy plugin add <repo url>` (or ships in the package if Omarchy supports system plugin dirs).
- **depends_on:** s4, s5, s6
- **likely_files:** `packaging/aur/PKGBUILD`
- **acceptance:**
  - [ ] `makepkg` builds clean in an Arch container
  - [ ] Publishing to AUR only on Merlin's go (outward action)

## Dependency graph

```
s1 → s2, s3
s2 → s4, s5, s6
s3 → s6 (useful rows)
s4, s5, s6 → s7
```

## Parallel batches

- **Batch 1:** s1
- **Batch 2** (after s1): s2, s3
- **Batch 3** (after s2): s4, s5, s6 (s6 after its mockup is picked)
- **Batch 4:** s7 (public phase)

## Notes

- Omarchy plugin facts (web, 2026-12-04, not yet checked on Merlin's machine): plugins are a folder or git repo with manifest.json + QML; kinds bar-widget, panel, overlay, menu; `omarchy plugin add|enable|validate`; dev loop via symlink into `~/.config/omarchy/plugins/`; no sandbox. API is new, may shift. Manual: https://omarchy.org/manual/shell-plugins/
- s1 is the big one (~15k lines of non-UI code, ~70% portable as is). Blockers: os.Logger in ~15 files, FSEvents watcher, Darwin stat/fts details, macOS paths baked into rules, SwiftUI types inside `GrowthCategory`. It touches the shipped Mac app: lands only with green Mac tests and Merlin's ok.
- Side win of s1: most of the core test suite runs on the box, so many future Mac fixes need no Mac queue.
- Linux permission gap: root-owned dirs (/var/lib/docker, /var/cache/pacman) may be unreadable. Treat as "not readable", same rule as the open Full Disk Access item in STATE.
- Omarchy installs on btrfs; snapshots under `/.snapshots` must be excluded from scope.
- Port survey (2026-12-01): file-level detail in the orchestrator session; key files listed under s1.
