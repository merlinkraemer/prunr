# Night 10 Dec - T1 data tests (branch night/N10-tests)

Tests only. No app, scan, storage or UI code changed. All fixture paths are synthetic (`/Users/tester/...` or the test host's isolated home).
Code written on dev, validated only through the Mac queue (see "Mac jobs").

## What was added

| Item | File | What it covers |
|---|---|---|
| B2 | `PrunrTests/MigrationV33RealShapeTests.swift` | Builds a v32 database (migrated up to `v32_classification_codes`, then seeded): ~2200 paths in deep dirs (node_modules trees, build output, photos, downloads, `~/Library/Caches` tool caches and app caches), classified working set, category totals, 2 snapshots (newest with the full payload), categorySnapshot rows, 30 days x 4 categories of journal buckets with mixed signs and sources. Migrates to v33 three ways (migrator, second run, the real `DatabaseManager.initialize(at:)` launch path). Asserts: no row lost or resized (paths, dirs, workingSetEntry, snapshot, snapshotEntry, categorySnapshot, journal counts and byte sums), tool caches (`ccache pip pnpm yarn Homebrew`, incl. case-insensitive match) move to developer while app caches stay, every other path keeps its category, `workingSetCategoryTotal` rebuilt = classification sums = working set total with no empty rows, drilldown index back to `building`, `foreign_key_check` empty, `integrity_check` ok, classification codes still integers, re-running is a no-op, and a DB with no tool caches leaves totals and index state untouched. |
| B6 | `PrunrTests/DatabaseGrowthSimulationTests.swift` | 90 simulated days x 2 scans/day over a synthetic home (~1900 stable files + ~400-1500 churning cache/build files, a 500-file checkout every 10 days deleted 14 days later, ~2% size drift). Per scan: snapshot, entries, `replaceWorkingSetSubtree`, category snapshots, `markSnapshotComplete`, journal deltas. After each day: `performAutoCleanup` + `pruneGrowthJournal`. Time passes by ageing snapshot rows by one day (cleanup reads the real clock). Prints and attaches a table (file MB, live MB, free MB, snapshots, snapshotEntry rows, paths, journal buckets/days). Asserts plateau (day 90 vs day 45 file and live bytes), free pages stay <= live, snapshots within retention, journal within 30 days, only the newest payload kept, no orphaned paths. |
| B3 | `PrunrTests/GrowthTextFormatTests.swift` | `formattedBytes` (zero, unit boundaries, rounding away from ties, huge, negative), `signedBytes`, `spokenChangeAmount`, `WeeklyChange` (1 MiB floor both directions, amount text, unknown states never zero, day one, Int64 extremes), `SmallerChanges.label`. One `XCTExpectFailure` documents a cosmetic quirk (below). |
| B4 | `PrunrTests/LowDiskThresholdTests.swift` | See note: Prunr has no free-space alert. Tests the gates that implement "low disk": launch migration headroom (the "needs about N of free disk space" alert) incl. cap and monotonicity, `ensureMigrationHeadroom` for missing/tiny DB, the alert error text, compaction rewrite requirement and gate edges, startup thresholds (64 MiB reclaim, 32 MiB WAL, 12 h cleanup, 60 s checkpoint, clock moved back), and the failed-conversion backoff (1 d then 7 d, boundary to the second, clock moved back = still suppressed). |
| flaky test | `PrunrTests/PerfBaselineTests.swift` | `testPerfFeedRebuildOnFixture`: see root cause below. |

Notes on scope: there is no "growth sentence" formatter as a single function; B3 covers the real amount/sentence helpers (`formattedBytes`, `signedBytes`, `spokenChangeAmount`, `WeeklyChange.amountText`, `SmallerChanges.label`). "One category / many categories" has no formatter to test. `PlacePageNotes` is already covered by `GrowthJournalDetailTests`. Existing tests already covered some B4 boundaries (`StartupMaintenancePlanTests`, `DatabaseStartupTests`); the new file adds the missing edges rather than repeating them.

## Findings

1. Cosmetic: `formattedBytes` just below a unit boundary prints `1000 KB` / `1000 MB` / `1000.0 GB` instead of rolling over (999_999 -> "1000 KB"). Pinned with `XCTExpectFailure` in `testJustBelowAUnitBoundaryShouldRollOver`; delete the expectation when fixed. Not changed (not in scope).
2. Latent crash, unreachable today: `signedBytes`, `spokenChangeAmount` and `PlacePageNotes` call `abs(Int64)`; `Int64.min` traps. No test covers it because it would kill the test process. Byte totals cannot reach that value.
3. Flake root cause (PerfBaselineTests.testPerfFeedRebuildOnFixture): not a timing bound. The failing assertion is `rows > 0` ("0 is not greater than 0"; Mac jobs bb9fdf9 and a34c659). The previous test leaves the test host's own work running against the shared `DatabaseManager.shared`; the log shows an automatic full scan of the empty test home finishing right after the fixture seeds ("Scan completed successfully: 0 files scanned" then "Query planner optimize failed: Database has not been initialized"). That scan removes the fixture files, so the journal rows net to zero. Fix applied (test only): the fixture is deterministic, so retry up to 5 times on a fresh DB with a 1 s pause, report attempts as `PERF feed.fixture.attempts`, and fail only if every attempt is empty. Proper fix (not done, app/test-host change): stop the test host from starting monitoring/scans, or isolate `DatabaseManager.shared` per test.

## Mac jobs

All jobs queued with the main repo dir so they survive worktree cleanup. The Mac lanes were busy with other projects' long jobs, so each run waited 30-60 min.

| Job | Commit | Result |
|---|---|---|
| 20261210-135415-prunr-444976302-test | 4449763 (B2+B6 only) | FAIL(65), compile errors only: `mb()` needed explicit `self` in a closure (B6), `Set<String>.last` (B2). Fixed. |
| 20261210-135821-prunr-c8c0cc550-test | c8c0cc5 | FAIL(65), same compile errors (queued before the fix). |
| 20261210-142648-prunr-9df671ee6-test | 9df671e | FAIL(65), one compile error: `stride(by:)` took Int64 in LowDiskThresholdTests (Int expected). Fixed. |
| 20261210-150144-prunr-a779b5a7f-test | a779b5a | **PENDING** at the 2 h timebox (still waiting on the Mac lanes). First run with all new files compiling in theory; no test has run yet. |

Nothing has actually executed yet, so the B6 numbers are not available: the table is printed to the test log as `DB growth simulation: ...` (grep the log `build/mac/a779b5a7f-test-Prunr/30-test-Prunr.log`) and attached to the xcresult. The B6 thresholds (day 90 vs day 45 file <= 1.25x + 2 MB, live <= 1.15x + 1 MB, free <= live) were chosen without data; if the first run fails them, read the printed table before deciding whether it is a real unbounded-growth bug or a threshold to loosen. Likewise B2's `testAppStartupPathMigratesTheV32File` runs `DatabaseManager.initialize(at:)` against a hand-built v32 file and is the most likely to need a tweak if the real migrator differs from what the fixture assumes (snapshot/categorySnapshot column shapes).

Next step: `mac-queue show 20261210-150144-prunr-a779b5a7f-test`, fix any failures, requeue.
