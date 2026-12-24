import CoreServices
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
        MenuBarManager.lastFullScanDuration = nil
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

    // MARK: - When an owed scan starts by itself

    func testAnOwedScanComesWithinAnHourOnASmallHomeAndLaterOnAHugeOne() async throws {
        // (last scan took, expected pause)
        let cases: [(TimeInterval, TimeInterval)] = [
            (20, hour),
            (6 * 60, 12_000),
            (2 * hour, 24 * hour)
        ]
        for (duration, pause) in cases {
            try await withScannedRoot { _, manager in
                manager.isPermissionConfirmedForProtectedTraversal = true
                MenuBarManager.lastFullScanDuration = duration
                manager.recordFileWatcherChangeBatch(Self.burst())

                let delay = try XCTUnwrap(manager.lastScheduledRecentChangeRefreshDelay)
                XCTAssertEqual(delay, pause, accuracy: 60, "a scan of \(Int(duration)) s")
                XCTAssertTrue(manager.isWithinFullRescanCooldown(at: Date().addingTimeInterval(pause - 60)))
                XCTAssertFalse(manager.isWithinFullRescanCooldown(at: Date().addingTimeInterval(pause + 60)))
            }
        }
        XCTAssertEqual(MenuBarManager.owedScanPause(afterScanLasting: nil), 20_000, accuracy: 1)
    }

    func testWithoutFullAccessAnOwedScanWaitsForThePeriodicInterval() async throws {
        try await withScannedRoot { _, manager in
            manager.recordFileWatcherChangeBatch(Self.burst())
            XCTAssertGreaterThan(try XCTUnwrap(manager.lastScheduledRecentChangeRefreshDelay), 23 * self.hour)
        }
    }

    func testAScanRecordsHowLongItTook() async throws {
        MenuBarManager.lastFullScanDuration = 5_000
        try await withScannedRoot { root, manager in
            XCTAssertLessThan(try XCTUnwrap(MenuBarManager.lastFullScanDuration), 60)

            MenuBarManager.lastFullScanDuration = 5_000
            let missing = TrackedPath(url: Self.away(root), displayName: "Missing")
            _ = await manager.loadInventory(isAutomatic: true, trackedPathsOverride: [missing])
            XCTAssertEqual(MenuBarManager.lastFullScanDuration, 5_000, "a scan that failed at once says nothing about the cost")
        }
    }

    /// The loop of docs/cpu-leak-analysis-2026-06-15.md: a signal during and
    /// after every scan must not lead to the next scan.
    func testConstantBurstsCauseNoScanLoop() async throws {
        try await withScannedRoot { _, manager in
            manager.isPermissionConfirmedForProtectedTraversal = true
            let before = try await self.snapshotCount()
            for _ in 0..<50 {
                manager.recordFileWatcherChangeBatch(Self.burst())
                await manager.performOwedFullScan()
            }
            let after = try await self.snapshotCount()
            XCTAssertEqual(after, before)
            XCTAssertTrue(manager.needsAuthoritativeReconciliation)
            XCTAssertGreaterThan(try XCTUnwrap(manager.lastScheduledRecentChangeRefreshDelay), 0.9 * self.hour)
        }
    }

    // MARK: - Refresh pays what is owed

    func testRefreshStartsTheOwedScanAtOnce() async throws {
        try await withScannedRoot { root, _ in
            try await self.setSnapshotAge(6 * 60)
            let manager = MenuBarManager()
            await manager.checkBaseline()
            let sizeBefore = try await self.trackedBytes()
            try Data(repeating: 0x47, count: 4_000_000).write(to: root.appendingPathComponent("unzipped.bin"))
            manager.recordFileWatcherChangeBatch(Self.burst())
            XCTAssertGreaterThan(try XCTUnwrap(manager.lastScheduledRecentChangeRefreshDelay), 23 * self.hour)

            await manager.checkGrowth()

            let scanned = try await self.waitUntil(seconds: 20) { manager.fullScanDebt == nil && !manager.isLoading }
            XCTAssertTrue(scanned)
            let growth = try await self.trackedBytes() - sizeBefore
            XCTAssertGreaterThanOrEqual(growth, 4_000_000)
        }
    }

    func testRefreshDoesNotScanWithoutDebtOrRightAfterAScan() async throws {
        try await withScannedRoot { _, manager in
            let before = try await self.snapshotCount()
            manager.recordFileWatcherChangeBatch(Self.burst())
            for _ in 0..<3 { await manager.checkGrowth() }
            XCTAssertEqual(
                try XCTUnwrap(manager.lastScheduledRecentChangeRefreshDelay), 5 * 60, accuracy: 10,
                "the last scan ended seconds ago"
            )
            XCTAssertTrue(manager.needsAuthoritativeReconciliation)

            try await self.setSnapshotAge(2 * self.hour)
            let idle = MenuBarManager()
            await idle.checkBaseline()
            await idle.checkGrowth()
            try await Task.sleep(for: .seconds(2))
            let afterIdle = try await self.snapshotCount()
            XCTAssertEqual(afterIdle, before, "nothing was owed")
        }
    }

    func testRefreshScansDuringTheFailureBackoffOncePerClick() async throws {
        try await withScannedRoot(scanned: false) { root, manager in
            manager.noBaseline = false
            let missing = TrackedPath(url: Self.away(root), displayName: "Missing")
            _ = await manager.loadInventory(isAutomatic: true, trackedPathsOverride: [missing])
            XCTAssertEqual(manager.consecutiveFailedFullScans, 1)
            manager.recordFileWatcherChangeBatch(Self.burst())
            XCTAssertTrue(manager.isWithinFullRescanCooldown())

            await manager.checkGrowth()

            let scanned = try await self.waitUntil(seconds: 20) { manager.fullScanDebt == nil && !manager.isLoading }
            XCTAssertTrue(scanned)
            XCTAssertEqual(manager.consecutiveFailedFullScans, 0)
        }
    }

    /// Setup shows why the first scan failed. A retry on its own would wipe that (#220).
    func testAFailedFirstScanIsNotRepeatedByItself() async throws {
        try await withScannedRoot(scanned: false) { root, manager in
            manager.noBaseline = true
            manager.isPermissionConfirmedForProtectedTraversal = true
            manager.recordFileWatcherChangeBatch(Self.burst())
            let missing = TrackedPath(url: Self.away(root), displayName: "Missing")

            _ = await manager.loadInventory(trackedPathsOverride: [missing])

            XCTAssertNotNil(manager.errorMessage)
            XCTAssertTrue(manager.needsAuthoritativeReconciliation)
            XCTAssertFalse(manager.makeDiagnosticsContext().dirtyRefreshScheduled)
            await manager.checkGrowth()
            XCTAssertFalse(manager.makeDiagnosticsContext().dirtyRefreshScheduled)

            let succeeded = await manager.loadInventory()
            XCTAssertTrue(succeeded)
            manager.recordFileWatcherChangeBatch(Self.burst())
            XCTAssertTrue(manager.makeDiagnosticsContext().dirtyRefreshScheduled)
        }
    }

    // MARK: - Changed folders are read instead of everything

    func testANewFolderIsReadWithoutAFullScan() async throws {
        try await withScannedRoot { root, manager in
            let sizeBefore = try await self.trackedBytes()
            let snapshots = try await self.snapshotCount()
            let folder = root.appendingPathComponent("node_modules", isDirectory: true)
            for index in 0..<30 {
                let package = folder.appendingPathComponent("package-\(index)/lib", isDirectory: true)
                try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
                for file in 0..<20 {
                    try Data(repeating: 0x50, count: 8_192).write(to: package.appendingPathComponent("\(file).js"))
                }
            }
            manager.recordFileWatcherChangeBatch(Self.burst(folders: [folder]))
            XCTAssertNil(manager.fullScanDebt)
            XCTAssertEqual(try XCTUnwrap(manager.folderReadDelay), 10, accuracy: 1, "the install may still run")

            let read = try await self.waitUntil(seconds: 40) { manager.changedFolders.isEmpty && !manager.isProcessingRecentChanges }
            XCTAssertTrue(read)

            let growth = try await self.trackedBytes() - sizeBefore
            XCTAssertGreaterThanOrEqual(growth, 600 * 8_192)
            XCTAssertFalse(manager.hasPendingRecentChanges)
            let snapshotsAfter = try await self.snapshotCount()
            XCTAssertEqual(snapshotsAfter, snapshots)

            try FileManager.default.removeItem(at: folder)
            manager.recordFileWatcherChangeBatch(Self.burst(folders: [folder]))
            await manager.checkGrowth()
            let sizeAfterRemoval = try await self.trackedBytes()
            XCTAssertEqual(sizeAfterRemoval, sizeBefore)
        }
    }

    func testAFolderThatKeepsChangingIsReadRarely() async throws {
        try await withScannedRoot { root, manager in
            let folder = root.appendingPathComponent("build", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in 0..<500 { try Data(repeating: 0x51, count: 4_096).write(to: folder.appendingPathComponent("\(file).o")) }
            manager.recordFileWatcherChangeBatch(Self.burst(folders: [folder]))
            let started = Date()
            await manager.performRecentChangeRefresh(includingFolders: true)
            let took = Date().timeIntervalSince(started)
            XCTAssertTrue(manager.changedFolders.isEmpty)

            manager.recordFileWatcherChangeBatch(Self.burst(folders: [folder]))

            let delay = try XCTUnwrap(manager.folderReadDelay)
            XCTAssertGreaterThanOrEqual(delay, 10)
            XCTAssertLessThanOrEqual(delay, max(10, took / 0.03) + 1)
            XCTAssertLessThan(try XCTUnwrap(manager.updatedAt), Date().addingTimeInterval(0.001))
            XCTAssertLessThanOrEqual(try XCTUnwrap(manager.updatedAt), try XCTUnwrap(manager.changedFolders.values.min()))
        }
    }

    func testAFullScanTakesOverChangedFoldersAndGivesThemBackWhenItFails() async throws {
        try await withScannedRoot { root, manager in
            let folder = root.appendingPathComponent("new", isDirectory: true)
            manager.recordFileWatcherChangeBatch(Self.burst(folders: [folder]))
            let missing = TrackedPath(url: Self.away(root), displayName: "Missing")
            _ = await manager.loadInventory(isAutomatic: true, trackedPathsOverride: [missing])
            XCTAssertEqual(manager.changedFolders.count, 1)

            let succeeded = await manager.loadInventory(isAutomatic: true)
            XCTAssertTrue(succeeded)
            XCTAssertTrue(manager.changedFolders.isEmpty)
        }
    }

    /// 3,000 deleted files and their folders in one batch, like a big Trash being emptied (#221).
    func testABigDeletionIsReadWithoutAFullScan() async throws {
        try await withScannedRoot { root, manager in
            let sizeBefore = try await self.trackedBytes()
            let snapshots = try await self.snapshotCount()
            let big = root.appendingPathComponent("old/big", isDirectory: true)
            var paths: [String] = []
            for index in 0..<60 {
                let folder = big.appendingPathComponent("sub-\(index)", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                for file in 0..<50 {
                    let url = folder.appendingPathComponent("\(file).o")
                    try Data(repeating: 0x54, count: 4_096).write(to: url)
                    paths.append(url.path)
                }
                paths.append(folder.path)
            }
            paths.append(big.path)
            manager.recordFileWatcherChangeBatch(Self.burst(folders: [big]))
            await manager.performRecentChangeRefresh(includingFolders: true)
            let sizeWithFolder = try await self.trackedBytes()
            XCTAssertGreaterThanOrEqual(sizeWithFolder - sizeBefore, 3_000 * 4_096)

            try FileManager.default.removeItem(at: big)
            let removedFile = Self.flags(kFSEventStreamEventFlagItemRemoved)
            let removedFolder = Self.flags(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsDir)
            let flags = paths.map { $0.hasSuffix(".o") ? removedFile : removedFolder }
            var recent = FSEventsWatcher.RecentFolders(watchedRoots: [root.path])
            recent.note(paths: paths, flags: flags)
            let batch = try XCTUnwrap(FSEventsWatcher.classifyEvents(paths: paths, flags: flags, folders: recent))
            XCTAssertEqual(batch.changedFolders, [big.path])

            let trashPaths = paths.map { $0.replacingOccurrences(of: "/old/big", with: "/.Trash/big") }
            recent.note(paths: trashPaths, flags: flags)
            let trash = FSEventsWatcher.classifyEvents(paths: trashPaths, flags: flags, folders: recent)
            XCTAssertEqual(trash?.changedFolders.map { ($0 as NSString).lastPathComponent }, ["big"])
            XCTAssertEqual(trash?.changedFolders.first?.contains("/.Trash/"), true)

            manager.recordFileWatcherChangeBatch(batch)
            await manager.performRecentChangeRefresh(includingFolders: true)

            let sizeAfter = try await self.trackedBytes()
            XCTAssertEqual(sizeAfter, sizeBefore)
            XCTAssertNil(manager.fullScanDebt)
            let snapshotsAfter = try await self.snapshotCount()
            XCTAssertEqual(snapshotsAfter, snapshots)
        }
    }

    // MARK: - Which folders cover a burst

    func testABurstInsideANewFolderIsCoveredByThatFolder() throws {
        var recent = FSEventsWatcher.RecentFolders(watchedRoots: ["/Users/me"])
        let created = Self.flags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsDir)
        let file = Self.flags(kFSEventStreamEventFlagItemCreated)
        recent.note(paths: ["/Users/me/app/node_modules"], flags: [created])

        // A later batch no longer names the folder itself.
        let inside = (0..<2_000).map { "/Users/me/app/node_modules/pkg-\($0 % 300)/f\($0).js" }
        let paths = inside + ["/Users/me/.zsh_history"]
        let flags = Array(repeating: file, count: paths.count)
        recent.note(paths: paths, flags: flags)
        let batch = try XCTUnwrap(FSEventsWatcher.classifyEvents(paths: paths, flags: flags, folders: recent))

        XCTAssertEqual(batch.changedFolders, ["/Users/me/app/node_modules"])
        XCTAssertEqual(batch.changedPaths.map(\.path), ["/Users/me/.zsh_history"])
        XCTAssertFalse(batch.requiresFullRescan)
    }

    func testManyNewPackagesAreCoveredByTheFolderAroundThem() throws {
        var recent = FSEventsWatcher.RecentFolders(watchedRoots: ["/Users/me"])
        let created = Self.flags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsDir)
        let paths = (0..<300).map { "/Users/me/app/node_modules/pkg-\($0)" }
        let flags = Array(repeating: created, count: paths.count)
        recent.note(paths: paths, flags: flags)
        let batch = try XCTUnwrap(FSEventsWatcher.classifyEvents(paths: paths, flags: flags, folders: recent))
        XCTAssertEqual(batch.changedFolders, ["/Users/me/app/node_modules"])
        XCTAssertTrue(batch.changedPaths.isEmpty)
    }

    func testABurstNoFolderCoversStillOwesAFullScan() throws {
        let created = Self.flags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsDir)
        let dropped = Self.flags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped)
        let file = Self.flags(kFSEventStreamEventFlagItemCreated)

        // New folders directly in the watched root: the folder around them is the root.
        var recent = FSEventsWatcher.RecentFolders(watchedRoots: ["/Users/me"])
        let topLevel = (0..<300).map { "/Users/me/dir-\($0)" }
        let topLevelFlags = Array(repeating: created, count: 300)
        recent.note(paths: topLevel + ["/Users/me"], flags: topLevelFlags + [created])
        var batch = try XCTUnwrap(FSEventsWatcher.classifyEvents(paths: topLevel, flags: topLevelFlags, folders: recent))
        XCTAssertTrue(batch.changedFolders.isEmpty)
        XCTAssertEqual(batch.dirtyReason, "directory-heavy")

        // Too much outside the new folder.
        recent.note(paths: ["/Users/me/new/a"], flags: [created])
        let outside = ["/Users/me/new/a/x"] + (0..<1_500).map { "/Users/me/Pictures/\($0).jpg" }
        batch = try XCTUnwrap(FSEventsWatcher.classifyEvents(
            paths: outside,
            flags: Array(repeating: file, count: outside.count),
            folders: recent
        ))
        XCTAssertTrue(batch.changedFolders.isEmpty)
        XCTAssertEqual(batch.dirtyReason, "path-cap-exceeded")

        // macOS lost events: no folder is known to hold them all.
        batch = try XCTUnwrap(FSEventsWatcher.classifyEvents(paths: ["/Users/me/new/a"], flags: [dropped], folders: recent))
        XCTAssertTrue(batch.changedFolders.isEmpty)
        XCTAssertTrue(batch.requiresFullRescan)
    }

    func testRecentFoldersAreForgottenAndLimited() {
        var recent = FSEventsWatcher.RecentFolders(watchedRoots: ["/Users/me"])
        let created = Self.flags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsDir)
        let now = Date()
        for index in 0..<100 {
            recent.note(paths: ["/Users/me/p\(index)/new"], flags: [created], at: now.addingTimeInterval(Double(index)))
        }
        XCTAssertNil(recent.folder(covering: "/Users/me/p0/new/file"))
        XCTAssertEqual(recent.folder(covering: "/Users/me/p99/new/a/file"), "/Users/me/p99/new")
        XCTAssertNil(recent.folder(covering: "/Users/me/p99/newer/file"))
        recent.note(paths: [], flags: [], at: now.addingTimeInterval(20 * 60))
        XCTAssertNil(recent.folder(covering: "/Users/me/p99/new/file"))
    }

    // MARK: - The timer survives being cancelled (#71, #23)

    func testRefreshRightAfterABurstDoesNotCancelTheOwedScan() async throws {
        try await withScannedRoot(scanned: false) { _, manager in
            manager.noBaseline = false
            manager.recordFileWatcherChangeBatch(Self.burst())
            await manager.checkGrowth()

            let scanned = try await self.waitUntil(seconds: 40) { manager.lastFullScanCompletedAt != nil }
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

            XCTAssertEqual(manager.fullScanProblem, .folderMissing(path: root.path))
            XCTAssertNil(manager.lastManualRefreshAt)
            let sizeWhileMissing = try await self.trackedBytes()
            XCTAssertEqual(sizeWhileMissing, sizeBefore, "a missing folder is not a deleted one")

            await manager.performSilentReconciliation()
            await manager.performSilentReconciliation()
            XCTAssertEqual(manager.consecutiveFailedFullScans, 2)
            XCTAssertEqual(manager.fullScanProblem, .folderMissing(path: root.path))

            try FileManager.default.moveItem(at: Self.away(root), to: root)
            await manager.updateMissingFolders()

            XCTAssertNil(manager.fullScanProblem)
            XCTAssertEqual(manager.fullScanDebt?.watcherWasBlind, true)
            XCTAssertLessThanOrEqual(try XCTUnwrap(manager.lastScheduledRecentChangeRefreshDelay), self.hour)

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

            let refused = root.deletingLastPathComponent().appendingPathComponent("PrunrRefused", isDirectory: true)
            try FileManager.default.createDirectory(at: refused, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: refused.path)
                try? FileManager.default.removeItem(at: refused)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: refused.path)
            _ = await manager.loadInventory(isAutomatic: true, trackedPathsOverride: [
                TrackedPath(url: refused, displayName: "Refused")
            ])
            XCTAssertEqual(manager.fullScanProblem, .accessDenied)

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

    private static func burst(reason: String = "directory-heavy", folders: [URL] = []) -> FSEventsWatcher.ChangeBatch {
        .init(
            changedPaths: [],
            requiresFullRescan: false,
            dirtyReason: reason,
            changedFolders: Set(folders.map(\.path)),
            rawEventCount: 300
        )
    }

    private static func flags(_ value: Int) -> FSEventStreamEventFlags {
        FSEventStreamEventFlags(value)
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

    /// Backoff timers of an old manager would scan the folders of a later test.
    private static func retire(_ manager: MenuBarManager) async {
        await manager.quiesceScansForScopeChange()
        await MenuBarManager.shared?.quiesceScansForScopeChange()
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
            let manager = MenuBarManager()
            if scanned {
                let succeeded = await manager.loadInventory(isAutomatic: true)
                XCTAssertTrue(succeeded)
            }
            do {
                try await body(root, manager)
            } catch {
                await Self.retire(manager)
                throw error
            }
            await Self.retire(manager)
        }
    }
}
