# N10 night: B7 watcher churn, FeedbackService network, legacy migrations (2026-12-10)

Branch `night/N10-watch`. Tests only (new files); no app code changed.

## 1. Watcher churn harness (B7 / O27a)

File: `PrunrTests/WatcherChurnTests.swift`. Real `FSEventsWatcher` (1.0 s latency, same flags as prod) on a temp tracked root, wired to `MenuBarManager.recordFileWatcherChangeBatch` exactly like `configureFileWatcher`. A background task writes synthetic browser-profile churn for 8 s: `History-wal` appends (4 KB) and truncates, `Cookies-journal` create/write/delete, `Network/Cookies-journal` create/write/delete, a leveldb `000003.log` append. DB writes counted with a GRDB `TransactionObserver` on the pool. Panel hidden (the idle case). Mac run, job 20261210-143823-prunr-da3f5342d-test:

| scenario | fs ops/s | raw FSEvents/s | watcher batches (8 s) | refresh passes (8 s) | DB commits | DB row changes | CPU during churn |
|---|---|---|---|---|---|---|---|
| heavy (~240 ops/s) | 238 | 151 | 41 | 8 | 13 | 111 | 6.2 % (includes the writer thread) |
| light (~28 ops/s) | 28 | 20 | 9 | 8 | 13 | 111 | 1.9 % |

After a 5 s drain: 0 dirty batches, 0 full-rescan batches, 0 inventory reloads, 0 feed rebuilds, presentation marked stale, nothing left pending. Both scenarios drained clean.

### Findings

- Coalescing works at the event level: 1903 FS ops became 1288 raw events, 44 batches and 10 refresh passes. Never escalated to dirty/full rescan; no inventory or feed work while the panel is hidden.
- It does not coalesce by rate. Heavy churn (238 ops/s) and light churn (28 ops/s) produce the same 8 refresh passes and the same 13 DB commits per 8 s. Once any WAL/journal file keeps moving, the app runs about one incremental refresh pass per second (debounce 1.5 s, non-replacing, plus pass time) and about 1.6 DB commits/s, indefinitely. The work per pass is small, but it never goes idle while a browser is active.
- Why: `FSEventsNoiseFilter` only ignores Prunr's own paths, `.DS_Store`/`.localized`/`Thumbs.db`/`desktop.ini`, `.swp/.swo`, a few Saved-State/Safari/CloudKit cache dirs. `-wal`, `-shm`, `-journal` outside Prunr's own dir pass straight into `pendingRecentChangePaths`, then `RecentChangeService.refreshChangedPaths` stats them and writes working-set/journal rows (13 commits, 111 row changes per 8 s above, mostly the same paths again).
- Extrapolation (not measured): with a browser active for 8 h, about 28k refresh passes and about 46k DB commits per day. Real browsers churn at the light rate or below most of the time, so the light row is the realistic one. Not a correctness problem; a steady background cost and SSD write source, and it keeps the process out of deep idle (the IdleCPU test's bound of 5 % is not threatened: 1.9 % was with the writer thread included).
- Measured batch rate under heavy churn is about 5/s, not 1/s: `NoDefer` delivers early as well as on the latency tick. Fine, since batches are cheap and only enqueue paths.

### Recommendation (no code change made)

1. Cheapest and highest value: add `-wal`, `-shm`, `-journal` sidecars to `FSEventsNoiseFilter` ignored suffixes (apply to the file name, any directory). Their size is accounted for by the parent DB's growth on the next full/reconcile scan anyway, and the file-watcher path does not need them. Check that a legitimately huge `-wal` is not the only signal of growth anywhere; a full scan still counts it.
2. Complement: when the panel is hidden, stretch the debounce for pure-incremental passes (for example 15-30 s, like the dirty-root initial delay) since nothing renders the result; `presentationStale` already defers the UI work, so only DB commits are saved.
3. Optionally dedupe by path in the pending set within a window (already a `Set`, so this only helps across passes).

Adding a test for (1) is a one-liner in `FSEventsNoiseFilter` plus a case in the existing noise-filter tests; left to Merlin since it changes accounting behavior.

## 2. FeedbackService network path

`FeedbackService.send` calls `URLSession.shared` directly (no injection point), but the shared session honors globally registered `URLProtocol` classes, so a stub works with no app change. File: `PrunrTests/FeedbackServiceNetworkTests.swift` (8 tests): POST, URL, Content-Type, 30 s timeout, JSON key set, token equals `FeedbackService.sharedToken` (referenced, not copied), diagnostics base64, empty email omitted, 503 with JSON error to `.rejected(message)`, 503 non-JSON to generic rejection, 400/401/429/500, offline and timeout to `.networkUnavailable`, non-network URLError rethrown unmapped. All 8 passed on the Mac (job 20261210-143952-prunr-101b63a6b-test).

## 3. Legacy data-rewriting migrations

File: `PrunrTests/LegacyMigrationTests.swift` (6 tests): v7 path dedup (rows, paths, sums, FK check), v9 orphan cleanup (seeded with FKs off), v10 normalize (trailing slash and case merges, no dangling pathId), v12/v13 category snapshot reset (wipes all on any invalid row, keeps all when valid), full chain from a v6 shape with `integrity_check` and `foreign_key_check`. Characterization worth knowing: v10 merges `paths` rows but does not collapse `snapshotEntry`, so one snapshot can hold several entries for the same merged pathId (the v10 test pins 3 and prints `MIGRATION v10 ...`). Not asserted as a bug; sizes would double count if an old DB ever had such variants within one snapshot.
Not covered: seeding an orphan before v7 (GRDB's post-migration FK check may reject v7 itself for such a DB; untested, unknown).

## Mac jobs

| id | commit | result |
|---|---|---|
| 20261210-143823-prunr-da3f5342d-test | da3f5342d (watcher only) | 572 tests, 1 failure: my own too-tight batch bound (44 batches vs 39), fixed in 8cc0f12dc |
| 20261210-143952-prunr-101b63a6b-test | 101b63a6b | 586 tests, 1 failure (same too-tight bound); all 8 FeedbackServiceNetwork and 6 LegacyMigration tests passed |
| 20261210-152907-prunr-8cc0f12dc-test | 8cc0f12dc | still pending in the queue at 16:17 UTC (never started; lanes held by the two jobs above) |

An earlier other-worker job (9df671ee6) failed on a compile error in `LowDiskThresholdTests.swift` (not part of this branch).

Queue note: the harness did not hang. xcodebuild finished and wrote `steps.tsv` for da3f5342d at 15:24 UTC (277 s of tests) and for 101b63a6b at 15:33 UTC, but `mac-queue list` kept both as `running` until at least 16:17, which blocked both lanes and the final job. The stuck state is after the test step, in the queue runner, not in the tests. As a precaution the harness now always stops the stream and removes the DB observer via `defer` (commit 8d1f5c94d); every wait in it was already time-bounded (fixed sleeps, a duration-limited churn loop, no semaphores).
Final verdict on the last commits (8cc0f12dc bound fix, 8d1f5c94d teardown): not validated on the Mac; the only failure in both completed runs was the batch-count bound that 8cc0f12dc replaces.
