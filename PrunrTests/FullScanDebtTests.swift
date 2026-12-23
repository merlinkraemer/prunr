import XCTest
import GRDB
@testable import Prunr

/// The rule for full scans the list still needs (`MenuBarManager.FullScanDebt`):
/// ordinary changes keep flowing while one is owed, any full scan settles it,
/// and a failed one puts it back.
@MainActor
final class FullScanDebtTests: PrunrTestCase {
    private let hour: TimeInterval = 60 * 60

    override func tearDown() async throws {
        MenuBarManager.listCompleteThrough = nil
        try await super.tearDown()
    }

    // MARK: - Owed: ordinary changes keep flowing (#69)

    func testChangesAreAppliedWhileAFullScanIsOwed() async throws {
        try await withScannedRoot { root, manager in
            manager.recordFileWatcherChangeBatch(Self.burst())
            let sizeBefore = try await self.trackedBytes()

            try await self.change(root, "download.bin", bytes: 3_000_000, manager)
            await manager.performRecentChangeRefresh()

            let growth = try await self.trackedBytes() - sizeBefore
            XCTAssertGreaterThanOrEqual(growth, 3_000_000)
            XCTAssertTrue(manager.needsAuthoritativeReconciliation, "the burst itself still needs its full scan")
            XCTAssertTrue(manager.hasPendingRecentChanges)
        }
    }

    func testAScheduledPassRunsWhileAFullScanIsOwed() async throws {
        try await withScannedRoot { root, manager in
            manager.recordFileWatcherChangeBatch(Self.burst())
            let sizeBefore = try await self.trackedBytes()

            try await self.change(root, "download.bin", bytes: 3_000_000, manager)

            let applied = try await self.waitUntil(seconds: 10) { try await self.trackedBytes() > sizeBefore }
            XCTAssertTrue(applied, "no Refresh click is needed")
        }
    }

    func testABurstOfSingleFilesIsAppliedWithoutAFullScan() async throws {
        try await withScannedRoot { root, manager in
            let sizeBefore = try await self.trackedBytes()
            let files = (0..<300).map { root.appendingPathComponent("photo-\($0).jpg") }
            for file in files { try Data(repeating: 0x5A, count: 8_192).write(to: file) }

            manager.recordFileWatcherChangeBatch(.init(changedPaths: Set(files), requiresFullRescan: false))
            await manager.performRecentChangeRefresh()

            let growth = try await self.trackedBytes() - sizeBefore
            XCTAssertGreaterThanOrEqual(growth, 300 * 8_192)
            XCTAssertFalse(manager.needsAuthoritativeReconciliation)
        }
    }

    func testRefreshDoesNotClaimToBeUpToDateWhileAFullScanIsOwed() async throws {
        try await withScannedRoot { _, manager in
            manager.recordFileWatcherChangeBatch(Self.burst())
            try await Task.sleep(for: .milliseconds(50))
            let pressedAt = Date()

            await manager.checkGrowth()

            XCTAssertLessThan(try XCTUnwrap(manager.updatedAt), pressedAt)
        }
    }

    func testRefreshIsUpToDateWhenNothingIsOwed() async throws {
        try await withScannedRoot { root, manager in
            let pressedAt = Date()
            try await self.change(root, "note.txt", bytes: 10_000, manager)

            await manager.checkGrowth()

            XCTAssertGreaterThanOrEqual(try XCTUnwrap(manager.updatedAt), pressedAt)
        }
    }

    // MARK: - Running and done (#70)

    func testTheBackgroundScanSettlesTheDebt() async throws {
        try await withScannedRoot { root, manager in
            manager.isPermissionConfirmedForProtectedTraversal = true
            manager.recordFileWatcherChangeBatch(Self.burst())

            await manager.performSilentReconciliation()

            XCTAssertFalse(manager.needsAuthoritativeReconciliation)
            XCTAssertFalse(manager.hasPendingRecentChanges)
            XCTAssertNil(manager.pendingDirtyReason)

            let sizeBefore = try await self.trackedBytes()
            try await self.change(root, "after.bin", bytes: 2_000_000, manager)
            await manager.performRecentChangeRefresh()
            let growth = try await self.trackedBytes() - sizeBefore
            XCTAssertGreaterThanOrEqual(growth, 2_000_000)
        }
    }

    func testSignalsDuringABackgroundScanAreNewDebtAndNewWork() async throws {
        try await withScannedRoot { root, manager in
            manager.isPermissionConfirmedForProtectedTraversal = true
            let scan = Task { await manager.performSilentReconciliation() }
            while !manager.isReconciling { await Task.yield() }

            manager.recordFileWatcherChangeBatch(Self.burst(reason: "during-scan"))
            try await self.change(root, "during.bin", bytes: 1_000_000, manager)
            await scan.value

            XCTAssertEqual(manager.pendingDirtyReason, "during-scan")
            let applied = try await self.waitUntil(seconds: 10) {
                manager.makeDiagnosticsContext().pendingRecentChangePathCount == 0
            }
            XCTAssertTrue(applied, "a change during the scan must not wait for the next event")
        }
    }

    // MARK: - Failed or stopped (#24, #77)

    func testAFailedScanPutsTheDebtAndTheQueuedPathsBack() async throws {
        try await withScannedRoot { root, manager in
            manager.isPermissionConfirmedForProtectedTraversal = true
            manager.recordFileWatcherChangeBatch(Self.burst())
            try await self.change(root, "queued.bin", bytes: 1_000_000, manager)
            try FileManager.default.moveItem(at: root, to: Self.away(root))

            await manager.performSilentReconciliation()
            XCTAssertEqual(manager.pendingDirtyReason, "directory-heavy")
            XCTAssertEqual(manager.makeDiagnosticsContext().pendingRecentChangePathCount, 1)

            let succeeded = await manager.loadInventory(isAutomatic: true)
            XCTAssertFalse(succeeded)
            XCTAssertEqual(manager.pendingDirtyReason, "directory-heavy")
            XCTAssertEqual(manager.makeDiagnosticsContext().pendingRecentChangePathCount, 1)
        }
    }

    func testAnOwedScanThatKeepsFailingBacksOff() async throws {
        try await withScannedRoot(scanned: false) { root, manager in
            manager.noBaseline = false
            try FileManager.default.removeItem(at: root)
            manager.recordFileWatcherChangeBatch(Self.burst())

            await manager.performOwedFullScan()
            XCTAssertEqual(manager.consecutiveFailedFullScans, 1)
            XCTAssertEqual(try XCTUnwrap(manager.lastScheduledRecentChangeRefreshDelay), 60, accuracy: 5)

            for _ in 0..<5 {
                manager.recordFileWatcherChangeBatch(Self.burst())
                await manager.performOwedFullScan()
            }
            XCTAssertEqual(manager.consecutiveFailedFullScans, 1, "events must not cause an attempt before the backoff ends")
        }
    }

    func testAnOwedScanWaitsForThePeriodicInterval() async throws {
        try await withScannedRoot { _, manager in
            let before = try await self.snapshotCount()
            manager.recordFileWatcherChangeBatch(Self.burst())
            await manager.performOwedFullScan()

            let after = try await self.snapshotCount()
            XCTAssertEqual(after, before)
            XCTAssertGreaterThan(try XCTUnwrap(manager.lastScheduledRecentChangeRefreshDelay), 23 * self.hour)
        }
    }

    // MARK: - The timer survives being cancelled (#71, #23)

    func testRefreshRightAfterABurstDoesNotCancelTheOwedScan() async throws {
        try await withScannedRoot(scanned: false) { _, manager in
            manager.noBaseline = false
            manager.recordFileWatcherChangeBatch(Self.burst())
            await manager.checkGrowth()

            let scanned = try await self.waitUntil(seconds: 40) { try await self.snapshotCount() == 1 }
            XCTAssertTrue(scanned)
        }
    }

    func testAnOwedScanIsScheduledAgainAfterAScopeChangeOrAScan() async throws {
        try await withScannedRoot { _, manager in
            manager.recordFileWatcherChangeBatch(Self.burst())
            await manager.quiesceScansForScopeChange()
            XCTAssertFalse(manager.makeDiagnosticsContext().dirtyRefreshScheduled)
            manager.recordFileWatcherChangeBatch(Self.burst())
            XCTAssertTrue(manager.makeDiagnosticsContext().dirtyRefreshScheduled)
        }
        try await withScannedRoot { _, manager in
            manager.recordFileWatcherChangeBatch(Self.burst())
            let succeeded = await manager.loadInventory(isAutomatic: true)
            XCTAssertTrue(succeeded)
            XCTAssertFalse(manager.makeDiagnosticsContext().dirtyRefreshScheduled)
            manager.recordFileWatcherChangeBatch(Self.burst())
            XCTAssertTrue(manager.makeDiagnosticsContext().dirtyRefreshScheduled)
        }
    }

    // MARK: - Periodic scan (#72)

    func testOpeningThePanelDoesNotStopThePeriodicScan() async throws {
        try await withScannedRoot { _, _ in
            try await self.setSnapshotAge(24 * self.hour - 4)
            MenuBarManager.listCompleteThrough = Date()

            let manager = MenuBarManager()
            await manager.configureMonitoringOnLaunch()
            XCTAssertFalse(manager.needsAuthoritativeReconciliation)
            await manager.loadInventoryFromLatestSnapshot(refreshedAt: Date())

            let scanned = try await self.waitUntil(seconds: 30) { try await self.snapshotCount() == 2 }
            XCTAssertTrue(scanned)
        }
    }

    // MARK: - Change list under steady writing (#73)

    func testSteadyWritingDoesNotPostponeTheChangeList() async throws {
        try await withScannedRoot { _, manager in
            try await Task.sleep(for: .seconds(3))
            let before = manager.changeFeedRefreshCount
            for _ in 0..<20 {
                manager.scheduleChangeFeedRefresh()
                try await Task.sleep(for: .milliseconds(300))
            }
            let reads = manager.changeFeedRefreshCount - before
            XCTAssertGreaterThanOrEqual(reads, 2)
            XCTAssertLessThanOrEqual(reads, 5, "at most one read per interval")
        }
    }

    // MARK: - Missing folder and failing scans (#56)

    func testAMissingFolderIsReportedAndScannedWhenItIsBack() async throws {
        try await withScannedRoot { root, manager in
            manager.isPermissionConfirmedForProtectedTraversal = true
            let sizeBefore = try await self.trackedBytes()
            try FileManager.default.moveItem(at: root, to: Self.away(root))
            manager.recordFileWatcherChangeBatch(.init(
                changedPaths: [root.appendingPathComponent("existing.bin")],
                requiresFullRescan: false
            ))

            await manager.checkGrowth()

            XCTAssertEqual(manager.fullScanProblem, .folderMissing(root.lastPathComponent))
            XCTAssertNil(manager.lastManualRefreshAt)
            let sizeWhileMissing = try await self.trackedBytes()
            XCTAssertEqual(sizeWhileMissing, sizeBefore, "a missing folder is not a deleted one")

            await manager.performSilentReconciliation()
            await manager.performSilentReconciliation()
            XCTAssertEqual(manager.consecutiveFailedFullScans, 2)
            XCTAssertEqual(manager.fullScanProblem, .folderMissing(root.lastPathComponent))

            try FileManager.default.moveItem(at: Self.away(root), to: root)
            await manager.updateMissingFolders()

            XCTAssertNil(manager.fullScanProblem)
            XCTAssertEqual(manager.fullScanDebt?.watcherWasBlind, true)
            XCTAssertLessThanOrEqual(try XCTUnwrap(manager.lastScheduledRecentChangeRefreshDelay), self.hour / 2)

            await manager.retryFullScan()
            XCTAssertNil(manager.fullScanDebt)
        }
    }

    func testTwoFailedScansInARowAreReportedUntilOneSucceeds() async throws {
        try await withScannedRoot { root, manager in
            let missing = TrackedPath(url: Self.away(root), displayName: "Missing")

            _ = await manager.loadInventory(isAutomatic: true, trackedPathsOverride: [missing])
            XCTAssertNil(manager.fullScanProblem, "one failure is retried quietly")
            _ = await manager.loadInventory(isAutomatic: true, trackedPathsOverride: [missing])
            XCTAssertEqual(manager.fullScanProblem, .scanFailed)

            await manager.retryFullScan()
            XCTAssertNil(manager.fullScanProblem)
        }
    }

    // MARK: - Gap since the app last ran (#119)

    func testGrowthWhilePrunrWasNotRunningOwesAScanSoonAfterLaunch() async throws {
        try await withScannedRoot { root, _ in
            try await self.setSnapshotAge(12 * self.hour)
            let lastWatched = Date().addingTimeInterval(-10 * self.hour)
            MenuBarManager.listCompleteThrough = lastWatched
            let sizeBefore = try await self.trackedBytes()
            try Data(repeating: 0x47, count: 4_000_000).write(to: root.appendingPathComponent("game.pak"))

            let manager = MenuBarManager()
            await manager.configureMonitoringOnLaunch()

            let debt = try XCTUnwrap(manager.fullScanDebt)
            XCTAssertEqual(debt.since.timeIntervalSince(lastWatched), 0, accuracy: 1)
            XCTAssertEqual(try XCTUnwrap(manager.lastScheduledRecentChangeRefreshDelay), 60, accuracy: 1)
            await manager.checkGrowth()
            XCTAssertLessThanOrEqual(try XCTUnwrap(manager.updatedAt), debt.since)

            await manager.performOwedFullScan()

            XCTAssertNil(manager.fullScanDebt)
            let growth = try await self.trackedBytes() - sizeBefore
            XCTAssertGreaterThanOrEqual(growth, 4_000_000)
        }
    }

    func testAShortGapOwesNoScan() async throws {
        try await withScannedRoot { _, _ in
            try await self.setSnapshotAge(12 * self.hour)
            MenuBarManager.listCompleteThrough = Date().addingTimeInterval(-2 * 60)

            let manager = MenuBarManager()
            await manager.configureMonitoringOnLaunch()

            XCTAssertNil(manager.fullScanDebt)
        }
    }

    func testAnUnpaidDebtIsRememberedAcrossARelaunch() async throws {
        try await withScannedRoot { _, manager in
            let now = Date()
            manager.rememberListCompleteThrough(at: now, isWatching: false)
            XCTAssertNil(MenuBarManager.listCompleteThrough)

            manager.recordFileWatcherChangeBatch(Self.burst())
            manager.rememberListCompleteThrough(at: now.addingTimeInterval(3 * self.hour), isWatching: true)
            let saved = try XCTUnwrap(MenuBarManager.listCompleteThrough)
            XCTAssertEqual(saved.timeIntervalSince(now), 0, accuracy: 5)
        }
    }

    // MARK: - Helpers

    private static func burst(reason: String = "directory-heavy") -> FSEventsWatcher.ChangeBatch {
        .init(changedPaths: [], requiresFullRescan: false, dirtyReason: reason, rawEventCount: 300)
    }

    private static func away(_ root: URL) -> URL {
        root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-away", isDirectory: true)
    }

    private func change(_ root: URL, _ name: String, bytes: Int, _ manager: MenuBarManager) async throws {
        let file = root.appendingPathComponent(name)
        try Data(repeating: 0x42, count: bytes).write(to: file)
        manager.recordFileWatcherChangeBatch(.init(changedPaths: [file], requiresFullRescan: false))
    }

    private func waitUntil(seconds: TimeInterval, _ condition: () async throws -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(200))
        }
        return try await condition()
    }

    private func trackedBytes() async throws -> Int64 {
        let pool = try XCTUnwrap(DatabaseManager.shared.dbPool)
        return try await pool.read { db in
            try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(sizeBytes), 0) FROM workingSetEntry") ?? 0
        }
    }

    private func snapshotCount() async throws -> Int {
        let id = SettingsStore.shared.mainTrackedPath.id
        return try await DatabaseManager.shared.fetchRecentSnapshots(trackedPathId: id, limit: 10).count
    }

    private func setSnapshotAge(_ age: TimeInterval) async throws {
        let pool = try XCTUnwrap(DatabaseManager.shared.dbPool)
        let date = Date().addingTimeInterval(-age)
        try await pool.write { db in
            try db.execute(sql: "UPDATE snapshot SET createdAt = ?", arguments: [date])
        }
    }

    /// A small tracked folder, scanned once by the manager unless `scanned` is false.
    private func withScannedRoot(
        scanned: Bool = true,
        _ body: @escaping @MainActor (URL, MenuBarManager) async throws -> Void
    ) async throws {
        let root = try createTrackedPathDirectory(named: "PrunrDebt")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: Self.away(root))
        }
        try Data(repeating: 0x41, count: 1_000_000).write(to: root.appendingPathComponent("existing.bin"))

        let settings = SettingsStore.shared
        let originalMainBasePath = settings.mainBasePath
        let originalInterval = settings.automaticFullScanIntervalHours
        let originalEnabledPathIDs = Set(settings.allTrackedPaths.filter { settings.isPathEnabled($0) }.map(\.id))
        defer {
            settings.setMainBasePath(URL(fileURLWithPath: originalMainBasePath, isDirectory: true))
            settings.automaticFullScanIntervalHours = originalInterval
            for path in settings.allTrackedPaths {
                settings.setPathEnabled(path, enabled: originalEnabledPathIDs.contains(path.id))
            }
            settings.hasPendingScopeChanges = false
        }
        settings.setMainBasePath(root)
        settings.automaticFullScanIntervalHours = 24
        for path in settings.allTrackedPaths {
            settings.setPathEnabled(path, enabled: path.id == settings.mainTrackedPath.id)
        }
        settings.hasPendingScopeChanges = false

        try await withEmptyTemporaryDatabase { _ in
            let manager = await MenuBarManager()
            if scanned {
                let succeeded = await manager.loadInventory(isAutomatic: true)
                XCTAssertTrue(succeeded)
            }
            try await body(root, manager)
        }
    }
}
