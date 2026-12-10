import XCTest
import Darwin
import GRDB
@testable import Prunr

/// B7 / O27a: browsers rewrite WAL/journal files constantly. These tests drive
/// the real watcher path (FSEventsWatcher -> MenuBarManager.recordFileWatcherChangeBatch
/// -> debounced incremental refresh -> RecentChangeService -> DB) with synthetic
/// WAL-style churn in a temp tree and print `WATCH ...` lines. Bounds are generous:
/// the point is the numbers, plus a guard that churn is coalesced.
@MainActor
final class WatcherChurnTests: PrunrTestCase {

    /// Counts committed write transactions and changed rows on the DB pool.
    private final class WriteCounter: TransactionObserver, @unchecked Sendable {
        private let lock = NSLock()
        private var _commits = 0
        private var _rowChanges = 0
        var commits: Int { lock.lock(); defer { lock.unlock() }; return _commits }
        var rowChanges: Int { lock.lock(); defer { lock.unlock() }; return _rowChanges }
        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
        func databaseDidChange(with event: DatabaseEvent) {
            lock.lock(); _rowChanges += 1; lock.unlock()
        }
        func databaseDidCommit(_ db: Database) {
            lock.lock(); _commits += 1; lock.unlock()
        }
        func databaseDidRollback(_ db: Database) {}
    }

    private final class BatchStats: @unchecked Sendable {
        var batches = 0
        var rawEvents = 0
        var paths = 0
        var dirty = 0
        var fullRescan = 0
    }

    private struct ChurnProfile {
        let name: String
        let seconds: Double
        /// Pause between synthetic file operations, in microseconds.
        let pauseMicros: UInt32
    }

    func testWALChurnHeavyIsCoalesced() async throws {
        try await runChurn(ChurnProfile(name: "heavy-200ops", seconds: 8, pauseMicros: 5_000))
    }

    func testWALChurnLightIsCoalesced() async throws {
        try await runChurn(ChurnProfile(name: "light-20ops", seconds: 8, pauseMicros: 50_000))
    }

    // MARK: - Harness

    private func runChurn(_ profile: ChurnProfile) async throws {
        let trackedRoot = try createTrackedPathDirectory(named: "PrunrWatchChurn")
        defer { try? FileManager.default.removeItem(at: trackedRoot) }

        try await withEmptyTemporaryDatabase { _ in
            try await self.withMainPathOnly(trackedRoot) {
                let trackedPath = SettingsStore.shared.mainTrackedPath
                let snapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPath.id)
                let snapshotId = try XCTUnwrap(snapshot.id)
                try await DatabaseManager.shared.addEntries(
                    to: snapshotId,
                    entries: [ScanResult(path: trackedRoot.appendingPathComponent("existing.bin").path, sizeBytes: 1_000_000)]
                )
                try await DatabaseManager.shared.rebuildWorkingSet(
                    from: snapshotId,
                    trackedPathId: trackedPath.id,
                    updatedAt: snapshot.createdAt
                )

                let manager = MenuBarManager()
                manager.isPopoverShown = false
                await manager.loadInventoryFromLatestSnapshot(refreshedAt: Date())

                // Browser-profile-like tree, all inside the tracked root.
                let profileDir = trackedRoot.appendingPathComponent("SyntheticBrowser/Default", isDirectory: true)
                let networkDir = profileDir.appendingPathComponent("Network", isDirectory: true)
                let levelDB = profileDir.appendingPathComponent("Local Storage/leveldb", isDirectory: true)
                for dir in [profileDir, networkDir, levelDB] {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                }

                let counter = WriteCounter()
                let pool = try XCTUnwrap(DatabaseManager.shared.dbPool)
                pool.add(transactionObserver: counter)

                // Same wiring as MenuBarManager.configureFileWatcher (1.0 s latency).
                let stats = BatchStats()
                let watcher = FSEventsWatcher(pathsToWatch: [trackedRoot], coalescingInterval: 1.0)
                watcher.setOnChange { [weak manager] batch in
                    stats.batches += 1
                    stats.rawEvents += batch.rawEventCount
                    stats.paths += batch.changedPaths.count
                    if batch.dirtyReason != nil { stats.dirty += 1 }
                    if batch.requiresFullRescan { stats.fullRescan += 1 }
                    manager?.recordFileWatcherChangeBatch(batch)
                }
                watcher.start()
                // Always tear the stream and DB observer down, even if a step throws.
                defer {
                    watcher.stop()
                    pool.remove(transactionObserver: counter)
                }
                try await Task.sleep(for: .milliseconds(500))

                let scheduleBefore = manager.recentChangeRefreshScheduleCount
                let execBefore = manager.recentChangeRefreshExecutionCount
                let reschedBefore = manager.recentChangeRefreshRescheduleCount
                let commitsBefore = counter.commits
                let rowsBefore = counter.rowChanges
                let cpuBefore = Self.processCPUSeconds()
                let wallStart = Date()

                let ops = await Self.runSyntheticChurn(
                    profileDir: profileDir, networkDir: networkDir, levelDB: levelDB,
                    seconds: profile.seconds, pauseMicros: profile.pauseMicros
                )

                let churnWall = Date().timeIntervalSince(wallStart)
                let cpuChurn = Self.processCPUSeconds() - cpuBefore
                let during = (
                    batches: stats.batches, raw: stats.rawEvents, paths: stats.paths,
                    sched: manager.recentChangeRefreshScheduleCount - scheduleBefore,
                    exec: manager.recentChangeRefreshExecutionCount - execBefore,
                    commits: counter.commits - commitsBefore,
                    rows: counter.rowChanges - rowsBefore
                )

                // Let the pipeline drain: latency 1 s + debounce 1.5 s + work.
                try await Task.sleep(for: .seconds(5))
                watcher.stop()

                let reschedTotal = manager.recentChangeRefreshRescheduleCount - reschedBefore
                func f(_ v: Double) -> String { String(format: "%.1f", v) }
                print(
                    "WATCH scenario=\(profile.name) churnSec=\(f(churnWall)) fsOps=\(ops) fsOpsPerSec=\(f(Double(ops) / churnWall))"
                    + " | during: batches=\(during.batches) rawEvents=\(during.raw) rawPerSec=\(f(Double(during.raw) / churnWall))"
                    + " batchPaths=\(during.paths) refreshScheduled=\(during.sched) refreshExecuted=\(during.exec)"
                    + " dbCommits=\(during.commits) dbRowChanges=\(during.rows) cpuPct=\(f(cpuChurn / churnWall * 100))"
                )
                print(
                    "WATCH scenario=\(profile.name) after-drain: batches=\(stats.batches) rawEvents=\(stats.rawEvents)"
                    + " dirtyBatches=\(stats.dirty) fullRescanBatches=\(stats.fullRescan)"
                    + " refreshScheduled=\(manager.recentChangeRefreshScheduleCount - scheduleBefore)"
                    + " refreshExecuted=\(manager.recentChangeRefreshExecutionCount - execBefore)"
                    + " reschedules=\(reschedTotal) dbCommits=\(counter.commits - commitsBefore)"
                    + " dbRowChanges=\(counter.rowChanges - rowsBefore)"
                    + " inventoryReloads=\(manager.inventoryReloadCount) feedRefreshes=\(manager.changeFeedRefreshCount)"
                    + " stale=\(manager.presentationStale) stillPending=\(manager.hasPendingRecentChanges)"
                )

                // Generous bounds: churn must actually reach the watcher, and be coalesced.
                XCTAssertGreaterThan(stats.batches, 0, "watcher saw no events from WAL churn")
                XCTAssertGreaterThan(ops, 20)
                let secondsWithDrain = profile.seconds + 5
                // Measured on the Mac: ~5 batches/s under heavy churn (NoDefer delivers early
                // as well as on the 1 s latency), still an order of magnitude below the op rate.
                XCTAssertLessThan(Double(stats.batches), Double(ops) / 10, "watcher batches not coalesced")
                // Debounce is 1.5 s: refresh passes are bounded by time, not by op count.
                let executed = manager.recentChangeRefreshExecutionCount - execBefore
                XCTAssertLessThan(Double(executed), secondsWithDrain, "refresh passes not coalesced")
                XCTAssertLessThan(executed, max(ops / 5, 10), "refresh passes scale with op count")
                // Hidden panel: churn must never trigger inventory reloads or feed rebuilds.
                XCTAssertEqual(manager.inventoryReloadCount, 1)
                XCTAssertEqual(manager.consecutiveFailedFullScans, 0)
            }
        }
    }

    /// Synthetic browser WAL/journal traffic, off the main actor. Returns the FS op count.
    private nonisolated static func runSyntheticChurn(
        profileDir: URL, networkDir: URL, levelDB: URL, seconds: Double, pauseMicros: UInt32
    ) async -> Int {
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let wal = profileDir.appendingPathComponent("History-wal")
            let cookiesJournal = profileDir.appendingPathComponent("Cookies-journal")
            let netJournal = networkDir.appendingPathComponent("Cookies-journal")
            let ldbLog = levelDB.appendingPathComponent("000003.log")
            let page = Data(repeating: 0x57, count: 4096)
            let small = Data(repeating: 0x4A, count: 512)
            fm.createFile(atPath: wal.path, contents: Data())
            fm.createFile(atPath: ldbLog.path, contents: Data())

            func append(_ data: Data, to url: URL) {
                guard let handle = try? FileHandle(forWritingTo: url) else { return }
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }

            var ops = 0
            var i = 0
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                switch i % 4 {
                case 0:
                    append(page, to: wal); ops += 1
                    if i % 200 == 0 { try? Data().write(to: wal); ops += 1 }  // checkpoint: truncate
                case 1:
                    // Rollback-journal lifecycle: create, write, delete.
                    fm.createFile(atPath: cookiesJournal.path, contents: small)
                    try? fm.removeItem(at: cookiesJournal); ops += 2
                case 2:
                    fm.createFile(atPath: netJournal.path, contents: small)
                    try? fm.removeItem(at: netJournal); ops += 2
                default:
                    append(small, to: ldbLog); ops += 1
                }
                i += 1
                usleep(pauseMicros)
            }
            try? fm.removeItem(at: wal)
            try? fm.removeItem(at: ldbLog)
            return ops
        }.value
    }

    private func withMainPathOnly(_ root: URL, _ body: () async throws -> Void) async throws {
        let settings = SettingsStore.shared
        let originalMainBasePath = settings.mainBasePath
        let originalEnabledPathIDs = Set(settings.allTrackedPaths.filter { settings.isPathEnabled($0) }.map(\.id))
        defer {
            settings.setMainBasePath(URL(fileURLWithPath: originalMainBasePath, isDirectory: true))
            for path in settings.allTrackedPaths {
                settings.setPathEnabled(path, enabled: originalEnabledPathIDs.contains(path.id))
            }
            settings.hasPendingScopeChanges = false
        }
        settings.setMainBasePath(root)
        for path in settings.allTrackedPaths {
            settings.setPathEnabled(path, enabled: path.id == settings.mainTrackedPath.id)
        }
        settings.hasPendingScopeChanges = false
        try await body()
    }

    private static func processCPUSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}
