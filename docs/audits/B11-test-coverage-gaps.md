# B11 - Test coverage gaps (2026-12-10, night N10)

Method: by-reference mapping (type/method names in `Prunr/` vs word hits in `PrunrTests/`), no coverage run. 570 test functions in 38 files; 44.5k lines total. Builds on `docs/test-gap-audit-2026-11-01.md` (Services focus); this report adds migrations, models, views, and dead-code interplay. "Zero" means no word reference in tests.

## Well covered (by reference)
EpisodeBuilder (1538-line suite), ChangeFeedStore, DrilldownIndex/OnDemand/Navigation, Unit rules/resolver/namer/owner (6 files), FileScanner watchdog/priority/fuzz, BaselineService regressions (37), MenuBarManager regressions (40, watcher scope clamp), replay harness for scripted FS runs, GrowthJournalDetail, FooterStatus, Onboarding flow.

## Zero or near-zero references

| Area | File:line | Refs | Risk if broken | Suggested test | Effort |
|---|---|---|---|---|---|
| Legacy migrations v1-v15 (data-rewriting: v7 path_dedup, v9 cleanup_orphaned_entries, v10 normalize_paths_nocase, v12/v13 category snapshot cleanups) | `Prunr/Database/DatabaseManager.swift` migrator block (about :330-515) | 0 name hits | A user upgrading from an old alpha loses/duplicates rows. Low frequency (alpha testers are mostly on v28+) but irreversible | Build a v1-shaped schema fixture with dup/mixed-case paths, run `migrate()`, assert row counts and uniqueness. Reuse `OwnerUnitsTests.swift:222` pattern (`migrator.migrate(queue, upTo:)`) | M |
| Migrations v16-v20, v28 (`drop_prefix_indexes`), v30 (`slim_working_set_entry`), v23 (`drilldown_index`, only as an upTo target) | `DatabaseManager+JournalDetail.swift:122,137`, `+Drilldown.swift:88` | 0-1 | v30 drops/rewrites a table; no direct test of data preserved | Per-migration "keeps rows, schema shape" tests like the existing `testJournalDetailMigrationAddsTheTableAndKeepsHistory`. Also one "full chain from v1 on a seeded DB" test that asserts `PRAGMA integrity_check` and `foreign_key_check` | M |
| Real-DB migration test is a skip on CI | `ReplayHarnessTests.swift:1011` (`XCTSkip` without a local DB) | n/a | The only full-chain guard never runs on the runner | Check in a small synthetic real-shaped DB fixture (the STATE B2 item) | M |
| `DeltaService` | `Services/DeltaService.swift` | 0 | Used only by dead `MainViewModel` (see B10) | Delete, no test | S |
| `FeedbackService` network path | `Services/FeedbackService.swift` (send, token header, payload) | only error mapping, `FeedbackServiceRegressionTests` | Feedback silently fails; STATE notes the shared token is shipped (`:90`) | Inject `URLSession` via `URLProtocol` stub; assert header, JSON body, 503/offline mapping | S |
| `PermissionsService` | `Services/PermissionsService.swift:60-241` | 2 (Smoke :2408, :2421) | FDA probing drives the permission banner. Only the happy path | Table test on `AccessProbeResult` -> report mapping; `debugForceFDADenied` hook already exists | S |
| `ScanService` | `Services/ScanService.swift` | 5, indirect via BaselineService | Failed-scan rollback (`restoreWorkingSetAfterFailedInlineScan`), `scanWithDrilldownIndex`, `captureVolumeFreeSpace` have no direct tests (per 11-01 audit) | Fault-injection: make `FileScanner` throw mid-scan on a temp tree, assert working set and journal are unchanged | M |
| `DiskSpaceService`, `PrunrInternalPaths`, `ScanFolderName` | small | 6-7 | Low | Covered enough | - |
| `SettingsStore` | `ViewModels/SettingsStore.swift` | 27 refs but 13 members dead (B10) | Settings persistence across launch (Keys, defaults migration, `testLegacyScanRulesSelectionMigratesToFolder` exists) | Round-trip test per key, default value test | S |
| Views (CategoryGrowthListView, ChangeRow, ChangeGroupRow, DriveBarView, SettingsView, UnitIconTile, ChangesHeaderView) | `Prunr/Views/*` | 0-17 | UI regressions only; panel snapshot harness exists (`PanelSnapshotTests`, `TestSupport/PanelSnapshot.swift`) | Add snapshot cases for row variants (long names, zero-size, negative delta) once the UI is frozen; UI work waits for Merlin | M |
| `DrilldownTransitionCoordinator` | `Views/DrilldownTransitionCoordinator.swift` | 0 | Nav animation state; guarded indirectly by `DrilldownNavigationGuardTests` | Pure-state test of transition phases | S |
| `HeadlessCommandRouter`, `E2ETestCommand`, `StressScanCommand` | `Services/*Command.swift` | 0 | Dev tooling only (run from CLI) | None | - |

## Riskiest untested logic, ranked
1. Migration chain on a real-shaped DB, run in CI (v1-v15 rewriters, v30 slim, v31 path dirs/FK). Highest user cost (data loss on upgrade). See also lessons.md (FK-check cost) - the immediate-FK guard test (`DatabaseStartupTests.swift:128`) exists but checks plan not data.
2. ScanService failed-scan rollback and cancel (corrupt working set after an aborted scan).
3. FSEventsWatcher failure modes: stream restart after error, `MustScanSubDirs`, event overflow -> forced full rescan (`requiresFullRescan` has only 3 test files). Needs a replay-harness scenario.
4. RecentChangeService rename/move pairs and delete-then-recreate (listed in 11-01 audit, still no test).
5. Feed building edge cases: DST `bucketStart`, `prune` at exact cutoff, day boundary in `EpisodeBuilder.swift:828` (`DateFormatter` with locale; see B13). Add a fixed-timezone/locale test matrix (UTC, Pacific/Auckland, Europe/Berlin DST days).
6. FeedbackService send path (small, easy win).

## Housekeeping
- `PrunrSmokeTests.swift` is 3256 lines; the 11-01 audit already asked for per-area files. Splitting is mechanical (S) and eases review.
- 3 tests (`PrunrSmokeTests.swift:1025,1338,1376`) test the dead `MainViewModel`. Port or delete with the type.
- Flaky `PerfBaselineTests.testPerfFeedRebuildOnFixture` (STATE backlog) should be tagged or moved out of the default test action.
- A real coverage run (`xcodebuild test -enableCodeCoverage YES` via `mac-queue`) would replace this by-reference estimate; effort S once a Mac session is available.
