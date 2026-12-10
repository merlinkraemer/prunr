import XCTest
@testable import Prunr

/// B4: the low-disk decisions. Prunr has no free-space alert of its own; "low
/// disk" is the set of gates that stop it from rewriting its database when the
/// volume is short: the launch migration headroom (which raises the "needs
/// about N of free disk space" alert), the compaction rewrite requirement, the
/// startup maintenance thresholds, and the failed-conversion backoff that keeps
/// a short disk from being retried on every launch (repeat suppression).
final class LowDiskThresholdTests: XCTestCase {
    private let mib: Int64 = 1024 * 1024
    private let gib: Int64 = 1024 * 1024 * 1024
    private let now: TimeInterval = 1_800_000_000
    private let hour: TimeInterval = 3_600

    // MARK: - Launch migration headroom (the launch alert)

    func testHeadroomIsOneAndAHalfDatabasesRoundedDown() {
        XCTAssertEqual(DatabaseManager.migrationHeadroomRequirement(databaseBytes: 0), 0)
        XCTAssertEqual(DatabaseManager.migrationHeadroomRequirement(databaseBytes: 1), 1, "1 + 0 rounds down")
        XCTAssertEqual(DatabaseManager.migrationHeadroomRequirement(databaseBytes: 3), 4)
        XCTAssertEqual(DatabaseManager.migrationHeadroomRequirement(databaseBytes: 100), 150)
    }

    func testHeadroomCapsAtEightGiB() {
        XCTAssertEqual(DatabaseManager.migrationHeadroomCapBytes, 8 * gib)
        // 1.5x lands exactly on the cap at 16/3 GiB.
        let atCap = (8 * gib * 2) / 3
        XCTAssertLessThanOrEqual(DatabaseManager.migrationHeadroomRequirement(databaseBytes: atCap), 8 * gib)
        XCTAssertEqual(DatabaseManager.migrationHeadroomRequirement(databaseBytes: atCap + 3 * mib), 8 * gib)
        XCTAssertEqual(DatabaseManager.migrationHeadroomRequirement(databaseBytes: Int64.max / 4), 8 * gib)
    }

    func testHeadroomIsMonotonic() {
        var previous: Int64 = -1
        for size in stride(from: Int64(0), through: 20 * gib, by: gib / 2) {
            let required = DatabaseManager.migrationHeadroomRequirement(databaseBytes: size)
            XCTAssertGreaterThanOrEqual(required, previous)
            previous = required
        }
    }

    func testHeadroomCheckPassesForMissingOrTinyDatabases() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrunrLowDisk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // No file: nothing to rewrite, nothing required.
        XCTAssertNoThrow(try DatabaseManager.ensureMigrationHeadroom(databasePath: directory.appendingPathComponent("none.db").path))

        let tiny = directory.appendingPathComponent("tiny.db")
        try Data(count: 4_096).write(to: tiny)
        XCTAssertNoThrow(try DatabaseManager.ensureMigrationHeadroom(databasePath: tiny.path))
    }

    func testLaunchAlertErrorCarriesTheNumbersAndPlainText() {
        let error = DatabaseManager.DatabaseError.insufficientDiskForMigration(required: 5_205_000_000, available: 1_000)
        let text = error.errorDescription ?? ""
        XCTAssertTrue(text.contains("5205000000"))
        XCTAssertTrue(text.contains("1000"))
        XCTAssertFalse(text.contains("\u{2014}") || text.contains("\u{2013}"))
        if case DatabaseManager.DatabaseError.insufficientDiskForMigration(let required, let available) = error {
            // The alert body reads "needs about <required>"; it uses formattedBytes.
            XCTAssertEqual(formattedBytes(required), "5.2 GB")
            XCTAssertLessThan(available, required)
        } else {
            XCTFail("expected insufficientDiskForMigration")
        }
    }

    // MARK: - Rewrite (compaction) requirement

    func testRewriteRequirementEdges() {
        // Empty database needs only the WAL.
        XCTAssertEqual(DatabaseCleanupService.rewriteDiskRequirement(pageCount: 0, freelistCount: 0, pageSize: 4_096, walBytes: 7), 7)
        // Freelist larger than the file (corrupt stats) clamps to zero live pages.
        XCTAssertEqual(DatabaseCleanupService.rewriteDiskRequirement(pageCount: 10, freelistCount: 50, pageSize: 4_096, walBytes: 0), 0)
        // All pages free: nothing live to copy.
        XCTAssertEqual(DatabaseCleanupService.rewriteDiskRequirement(pageCount: 10, freelistCount: 10, pageSize: 4_096, walBytes: 3), 3)
        // Live pages count twice (copy plus original).
        XCTAssertEqual(DatabaseCleanupService.rewriteDiskRequirement(pageCount: 1_000, freelistCount: 0, pageSize: 4_096, walBytes: 0), 8_192_000)
        // A multi-GB database does not overflow.
        let big = DatabaseCleanupService.rewriteDiskRequirement(pageCount: 3_000_000, freelistCount: 0, pageSize: 4_096, walBytes: 100 * mib)
        XCTAssertEqual(big, 3_000_000 * 4_096 * 2 + 100 * mib)
    }

    func testRewriteGateBoundaries() {
        XCTAssertTrue(DatabaseCleanupService.hasDiskForRewrite(requiredBytes: 0, availableBytes: 0))
        XCTAssertTrue(DatabaseCleanupService.hasDiskForRewrite(requiredBytes: 0, availableBytes: nil) == false, "unknown free space never proceeds")
        XCTAssertTrue(DatabaseCleanupService.hasDiskForRewrite(requiredBytes: 100, availableBytes: 100))
        XCTAssertFalse(DatabaseCleanupService.hasDiskForRewrite(requiredBytes: 100, availableBytes: 99))
        XCTAssertTrue(DatabaseCleanupService.hasDiskForRewrite(requiredBytes: 100, availableBytes: 101))
        XCTAssertFalse(DatabaseCleanupService.hasDiskForRewrite(requiredBytes: 1, availableBytes: 0))
        XCTAssertFalse(DatabaseCleanupService.hasDiskForRewrite(requiredBytes: 1, availableBytes: -5), "a negative reading is not space")
    }

    // MARK: - Startup thresholds

    private func plan(
        versionChanged: Bool = false,
        walBytes: Int64 = 0,
        freelistBytes: Int64 = 0,
        lastCleanupAt: TimeInterval? = nil,
        lastCheckpointAt: TimeInterval? = nil
    ) -> DatabaseCleanupService.StartupMaintenancePlan {
        DatabaseCleanupService.startupMaintenancePlan(
            versionChanged: versionChanged,
            walBytes: walBytes,
            freelistBytes: freelistBytes,
            lastCleanupAt: lastCleanupAt ?? now - 60,
            lastCheckpointAt: lastCheckpointAt ?? now - 10,
            now: now
        )
    }

    func testReclaimThresholdIsSixtyFourMiBInclusive() {
        XCTAssertFalse(DatabaseCleanupService.freePagesWorthReclaiming(freelistBytes: 64 * mib - 1))
        XCTAssertTrue(DatabaseCleanupService.freePagesWorthReclaiming(freelistBytes: 64 * mib))
        XCTAssertFalse(plan(freelistBytes: 64 * mib - 1).reclaimFreePages)
        XCTAssertTrue(plan(freelistBytes: 64 * mib).reclaimFreePages)
        XCTAssertTrue(plan(freelistBytes: 64 * mib).checkpoint, "reclaiming always checkpoints")
    }

    func testLargeWalThresholdIsThirtyTwoMiBInclusive() {
        let below = plan(walBytes: 32 * mib - 1)
        XCTAssertFalse(below.runCleanup)
        XCTAssertFalse(below.checkpoint)
        let at = plan(walBytes: 32 * mib)
        XCTAssertTrue(at.runCleanup)
        XCTAssertTrue(at.checkpoint)
    }

    func testCleanupIntervalIsTwelveHoursAndNeverRunIsDue() {
        XCTAssertFalse(plan(lastCleanupAt: now - 12 * hour + 1).runCleanup)
        XCTAssertTrue(plan(lastCleanupAt: now - 12 * hour).runCleanup)
        XCTAssertTrue(plan(lastCleanupAt: 0).runCleanup, "a fresh install cleans up on first launch")
        // A clock that moved backwards is not "due": no repeat run on every launch.
        XCTAssertFalse(plan(lastCleanupAt: now + 3_600).runCleanup)
    }

    func testCheckpointIntervalIsSixtySeconds() {
        XCTAssertFalse(plan(lastCheckpointAt: now - 59).checkpoint)
        XCTAssertTrue(plan(lastCheckpointAt: now - 60).checkpoint)
        XCTAssertTrue(plan(lastCheckpointAt: 0).checkpoint)
    }

    func testVersionChangeAloneRunsBothButNeverReclaims() {
        let result = plan(versionChanged: true)
        XCTAssertTrue(result.runCleanup)
        XCTAssertTrue(result.checkpoint)
        XCTAssertFalse(result.reclaimFreePages)
    }

    // MARK: - Failed-conversion backoff (repeat suppression)

    func testBackoffStepsFromOneDayToSevenDaysAndStaysThere() {
        let day: TimeInterval = 24 * hour
        XCTAssertEqual(DatabaseCleanupService.conversionBackoff(failureCount: 0), day)
        XCTAssertEqual(DatabaseCleanupService.conversionBackoff(failureCount: 1), day)
        XCTAssertEqual(DatabaseCleanupService.conversionBackoff(failureCount: 2), 7 * day)
        XCTAssertEqual(DatabaseCleanupService.conversionBackoff(failureCount: 50), 7 * day)
    }

    func testBackoffSuppressesRepeatsInsideTheWindowOnly() {
        let day: TimeInterval = 24 * hour
        // Never failed: not suppressed, whichever field is zero.
        XCTAssertFalse(DatabaseCleanupService.conversionBackoffActive(failedAt: 0, failureCount: 3, now: now))
        XCTAssertFalse(DatabaseCleanupService.conversionBackoffActive(failedAt: now - 10, failureCount: 0, now: now))
        // First failure: suppressed for a day, to the second.
        XCTAssertTrue(DatabaseCleanupService.conversionBackoffActive(failedAt: now, failureCount: 1, now: now))
        XCTAssertTrue(DatabaseCleanupService.conversionBackoffActive(failedAt: now - day + 1, failureCount: 1, now: now))
        XCTAssertFalse(DatabaseCleanupService.conversionBackoffActive(failedAt: now - day, failureCount: 1, now: now))
        // A second failure suppresses for a week, not a day.
        XCTAssertTrue(DatabaseCleanupService.conversionBackoffActive(failedAt: now - 2 * day, failureCount: 2, now: now))
        XCTAssertTrue(DatabaseCleanupService.conversionBackoffActive(failedAt: now - 7 * day + 1, failureCount: 2, now: now))
        XCTAssertFalse(DatabaseCleanupService.conversionBackoffActive(failedAt: now - 7 * day, failureCount: 2, now: now))
        // A clock set back after a failure keeps suppressing instead of retrying.
        XCTAssertTrue(DatabaseCleanupService.conversionBackoffActive(failedAt: now + day, failureCount: 1, now: now))
    }
}
