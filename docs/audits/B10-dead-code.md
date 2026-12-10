# B10 - Dead code report (2026-12-10, night N10)

Method: token counting over `Prunr/**/*.swift` (declaration names that occur once in app code), then manual checks of file-level and type-level use, plus tests. No build or index run, so dynamic use (KVO, `#selector`, string-based lookup, SwiftUI previews) is not excluded. Confidence: H = no reference in app or tests, M = used only by tests or only by itself, L = framework callback or possibly dynamic.

## A. Whole files / types (biggest wins)

| # | Where | Evidence | Conf | Fix | Effort / risk |
|---|---|---|---|---|---|
| 1 | `Prunr/ViewModels/MainViewModel.swift` (516 lines) | Only referenced by 3 tests in `PrunrTests/PrunrSmokeTests.swift` (1025, 1351, 1401); app UI runs on `MenuBarManager`. Looks like the pre-MenuBarManager view model. Holds `currentOnlyMode`, `scanCurrentState`, `updatePath`, `dismissError`, `ensureDirectory`, `formattedInterval/TimeSpan`, `generateTestData` (hardcodes `/Users/merlinkramer/...` at :312), all unreferenced elsewhere. | M | Delete file plus the 3 tests (or port their intent to MenuBarManager tests first). | M / low |
| 2 | `Prunr/ViewModels/PathManager.swift` (113) | Only mention of `PathManager` is its own declaration, 0 tests. All members (`customPaths`, `activeDefaults`, `addPath`, `removePath`, `removeCustomPaths`, `resetToDefaults`) unreferenced. `SettingsStore` replaced it. | H | Delete. | S / none |
| 3 | `Prunr/Services/CategoryDetectionService.swift` (63) | Type unreferenced in app and tests. Members `categorizeDeltas`, `filterBigItems/SmallItems`, `calculateTotalGrowth/CurrentSize` have no callers. | H | Delete. | S / none |
| 4 | `Prunr/Models/DiskAccountingResult.swift:96-100` | `typealias ReconciliationResult` marked deprecated; zero uses in app or tests. | H | Delete the alias. | S / none |
| 5 | `Prunr/Extensions/Logger+Prunr.swift:9` `Logger.reconciler` | Single occurrence (declaration). | H | Delete. | S / none |

## B. Unreferenced members (declaration is the only app hit, 0 tests unless noted)

SettingsStore (`Prunr/ViewModels/SettingsStore.swift`): `addTrackedPath` :294, `removeTrackedPath` :300, `isCommonPathSelected` :337, `applyRecommendedExtras` :367, `addScanIgnore` :397, `removeScanIgnore` :408, `addBoundary` :414, `removeBoundary` :420, `setBoundaryEnabled` :429, `markAutomaticFullScanIntervalChosenByUser` :269, `optionalCommonPaths` :167, `enabledOverviewPaths` :185, `enabledBoundaries` :200. Conf H, but check the Settings UI does not bind through key paths; if the whole Boundaries/scan-ignore editing feature is intentionally gone, `BoundaryConfig.matchesBoundary` (`Models/BoundaryConfig.swift:75`) goes with it. Effort S, risk low.

DatabaseManager (`Prunr/Database/DatabaseManager.swift`): `addEntry` :744, `fetchTopEntries` :1074, `fetchEntriesPaginated` :1097, `writeCategorySnapshot` :1261 (snapshot-entry era API). Conf H. Check tests before deleting (0 hits). S / low.

BaselineService (`Services/BaselineService.swift`): `getGrowthList` :300, `getCategoryInventory` :544. Conf H. Delete with `GrowthItem` pieces that become unused (`Models/GrowthCategory.swift:27 isBigFile`, `:37 growthText`, `:379 isDeveloperPath`; `Models/Delta.swift` `isGrowth` :47, `isShrinkage` :50, `percentChange` :41). Conf M (GrowthItem still used by DrilldownStore).

MenuBarManager (`Services/MenuBarManager.swift`): `accumulateGrowthStory` :3328, `folderNames` :322, `monitoredPathDisplay` :329, `lastScanStatusText` :744, `autoInitializeIfNeeded` :2162, `takeInitialSnapshot` :2097, `refreshVisibleInventory` :1618, `scheduleRecentChangeRefresh` :3129, `queueRequiresFullRescanFallback` :3572, `showPopover` :2512, `usePanel` :136 (always true, never read). Conf H for private ones; M for internal ones (could be called via selector). Removing them also shrinks the 3669-line file. M / low.

Other: `DiskAccountingResult.formattedCurrentFreeSpace/FreeSpaceDelta/UnexplainedDelta/shouldShowUnexplained` (:33-61), `ScanError.recoverySuggestion` (`Models/ScanError.swift:41`), `DriveBarView.bytesToGBString` (`Views/DriveBarView.swift:334`). Conf H, S.

## C. Debug / leftover code

- `MainViewModel.generateTestData` (:310) and `MenuBarManager.createTestDataAction` + helper (:2751) are `#if DEBUG` only but hardcode a personal absolute path (`/Users/merlinkramer/dev/projects/prunr/test_data`); both go away with item A1/B. S.
- `PermissionsService.swift:60` `debugForceFDADenied` UserDefaults key, DEBUG only; fine, keep, but undocumented. Conf n/a.
- `print(` in `E2ETestCommand.swift`, `StressScanCommand.swift`, `MarketingScreenshotRenderer.swift`: intentional headless CLI output (routed via `HeadlessCommandRouter`, called at `PrunrMenuBar.swift:31`). Keep. Note these ship in Release binaries (no `#if`); consider guarding the E2E/stress commands with a build flag if shipping surface matters. M / low.
- No TODO/FIXME/HACK markers in `Prunr/`. No `NSLog`. Only 4 `#if DEBUG` blocks.
- `DevMode.shared` (Services/DevMode.swift) is a runtime user toggle, not a compile flag; it gates sample data (`MarketingSample`, `FirstDayPreview`) in Release. Intentional per docs; leave.

## D. Config

- `project.yml:28` excludes `LegacyViews/**` but the directory no longer exists. Remove the exclude. S / none.
- `E2ETestCommand.swift` declares `E2EConfig` etc. with no external name hit; it is reached via `HeadlessCommandRouter` (StressScanCommand.swift:3). Not dead.

## Suggested order

1. Delete A2, A3, A4, A5, project.yml exclude (S, no test impact). 
2. Remove section B unreferenced members in one commit per file; build + `mac-queue test`.
3. Decide on MainViewModel (A1) with its 3 smoke tests.
Estimated removable: ~900-1300 lines.
