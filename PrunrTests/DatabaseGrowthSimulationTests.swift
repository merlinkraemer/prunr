import XCTest
import GRDB
@testable import Prunr

/// B6: does the database stay bounded over 90 days of use?
///
/// Simulates two full scans a day for 90 days over a synthetic home with
/// realistic churn (caches and build output come and go, projects appear and
/// are deleted, a few files change size), running the app's own maintenance
/// after every simulated day: `performAutoCleanup` (snapshot entry trimming,
/// orphaned paths, history retention) and the growth journal prune.
///
/// Time is simulated by ageing existing snapshot rows by one day before each
/// new day's scans, so the cleanup code (which reads the real clock) sees the
/// same ages it would see in production. The numbers are printed and attached
/// to the test result.
final class DatabaseGrowthSimulationTests: PrunrTestCase {
    private struct ChurnRNG: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private struct DayStats {
        let day: Int
        let fileBytes: Int64
        let liveBytes: Int64
        let freeBytes: Int64
        let snapshots: Int
        let snapshotEntries: Int
        let paths: Int
        let journalBuckets: Int
        let journalDays: Int
        let treeFiles: Int
    }

    /// The simulated home: a stable core plus churn that comes and goes.
    private struct Tree {
        let home: String
        var stable: [String] = []
        var churn: [String] = []
        var sizes: [String: Int64] = [:]
        var serial = 0

        init(home: String, rng: inout ChurnRNG) {
            self.home = home
            for project in 0..<30 {
                for pkg in 0..<10 {
                    addStable("\(home)/dev/proj-\(project)/node_modules/pkg-\(pkg)/lib/index.js", 12_000, &rng)
                    addStable("\(home)/dev/proj-\(project)/node_modules/pkg-\(pkg)/lib/deep/er/util.js", 4_000, &rng)
                }
                addStable("\(home)/dev/proj-\(project)/src/main.swift", 9_000, &rng)
            }
            for index in 0..<200 {
                addStable("\(home)/Pictures/2026/IMG_\(index).heic", 3_000_000, &rng)
            }
            for index in 0..<400 {
                addChurn("\(home)/Library/Caches/Google/Chrome/Default/Cache/f_\(index)", &rng)
            }
        }

        private mutating func addStable(_ path: String, _ base: Int64, _ rng: inout ChurnRNG) {
            stable.append(path)
            sizes[path] = base + Int64.random(in: 0..<base / 2 + 1, using: &rng)
        }

        mutating func addChurn(_ path: String, _ rng: inout ChurnRNG) {
            churn.append(path)
            sizes[path] = Int64.random(in: 2_000...2_000_000, using: &rng)
        }

        mutating func day(_ index: Int, rng: inout ChurnRNG, quiet: Bool) {
            let rate = quiet ? 1 : 4
            // New caches / build output.
            for _ in 0..<(25 * rate) {
                serial += 1
                let place = serial % 3 == 0
                    ? "\(home)/dev/proj-\(serial % 30)/target/debug/build/obj-\(serial)"
                    : "\(home)/Library/Caches/Google/Chrome/Default/Cache/f_\(serial)"
                addChurn(place, &rng)
            }
            // Deletions from churn, never below a floor.
            for _ in 0..<(22 * rate) where churn.count > 200 {
                let victim = Int(rng.next() % UInt64(churn.count))
                sizes[churn[victim]] = nil
                churn.swapAt(victim, churn.count - 1)
                churn.removeLast()
            }
            // Size changes on existing files (~2%).
            for path in stable.prefix(stable.count) where rng.next() % 50 == 0 {
                sizes[path, default: 1_000] += Int64(rng.next() % 4_000) + 1
            }
            // A new project every 10 days is checked out (500 files); the one
            // from 14 days ago is deleted again.
            if !quiet, index % 10 == 0 {
                for file in 0..<500 {
                    addChurn("\(home)/dev/checkout-\(index)/src/module-\(file % 25)/file-\(file).swift", &rng)
                }
            }
            if !quiet, index % 10 == 4 {
                let prefix = "\(home)/dev/checkout-\(index - 14)/"
                for path in churn where path.hasPrefix(prefix) { sizes[path] = nil }
                churn.removeAll { $0.hasPrefix(prefix) }
            }
        }

        var entries: [ScanResult] {
            (stable + churn).compactMap { path in sizes[path].map { ScanResult(path: path, sizeBytes: $0) } }
        }
    }

    private func fileSizes() -> (db: Int64, wal: Int64) {
        guard let path = DatabaseManager.shared.databasePath else { return (0, 0) }
        func size(_ file: String) -> Int64 {
            ((try? FileManager.default.attributesOfItem(atPath: file))?[.size] as? NSNumber)?.int64Value ?? 0
        }
        return (size(path), size(path + "-wal"))
    }

    private func stats(day: Int, treeFiles: Int) async throws -> DayStats {
        _ = try await DatabaseManager.shared.checkpointWalTruncate()
        let pool = try XCTUnwrap(DatabaseManager.shared.dbPool)
        let numbers = try await pool.read { db -> (Int64, Int64, Int, Int, Int, Int, Int) in
            let pageSize = try Int64.fetchOne(db, sql: "PRAGMA page_size") ?? 4_096
            let pages = try Int64.fetchOne(db, sql: "PRAGMA page_count") ?? 0
            let free = try Int64.fetchOne(db, sql: "PRAGMA freelist_count") ?? 0
            return (
                pageSize * (pages - free),
                pageSize * free,
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM snapshot") ?? 0,
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM snapshotEntry") ?? 0,
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM paths") ?? 0,
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM growthJournalBucket") ?? 0,
                try Int.fetchOne(db, sql: "SELECT COUNT(DISTINCT bucketStart) FROM growthJournalBucket") ?? 0
            )
        }
        return DayStats(
            day: day,
            fileBytes: fileSizes().db + fileSizes().wal,
            liveBytes: numbers.0,
            freeBytes: numbers.1,
            snapshots: numbers.2,
            snapshotEntries: numbers.3,
            paths: numbers.4,
            journalBuckets: numbers.5,
            journalDays: numbers.6,
            treeFiles: treeFiles
        )
    }

    private func mb(_ bytes: Int64) -> String { String(format: "%.2f", Double(bytes) / 1_048_576) }

    func testDatabaseSizeStaysBoundedOverNinetyDaysOfScans() async throws {
        // ~2 min: runs on demand only (`TEST_RUNNER_PRUNR_LONG_SCAN=1 xcodebuild test ...`).
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PRUNR_LONG_SCAN"] == "1", "long simulation, set PRUNR_LONG_SCAN=1")
        FixtureLibrary.useSyntheticHome()
        defer { FixtureLibrary.restoreProductionHome() }
        let home = FixtureLibrary.home
        let days = 90
        let scansPerDay = 2
        let retention = GrowthJournalService.historyWindowDays

        try await withEmptyTemporaryDatabase { trackedPathId in
            let manager = DatabaseManager.shared
            let pool = try XCTUnwrap(manager.dbPool)
            let trackedPath = TrackedPath(id: trackedPathId, url: URL(fileURLWithPath: home, isDirectory: true), displayName: "Home")
            var rng = ChurnRNG(state: 0x5052_554E_52)
            var tree = Tree(home: home, rng: &rng)
            let realNow = Date()
            var series: [DayStats] = []

            for day in 0..<days {
                // Time passes: everything already stored is a day older.
                if day > 0 {
                    try await pool.write { db in
                        try db.execute(sql: "UPDATE snapshot SET createdAt = strftime('%Y-%m-%d %H:%M:%f', createdAt, '-1 day')")
                    }
                }
                let simulatedDay = realNow.addingTimeInterval(TimeInterval(-86_400 * (days - 1 - day)))

                for scan in 0..<scansPerDay {
                    tree.day(day, rng: &rng, quiet: scan > 0)
                    let entries = tree.entries
                    let snapshot = try await manager.createSnapshot(trackedPathId: trackedPathId, freeBytes: 186_400_000_000)
                    let snapshotId = try XCTUnwrap(snapshot.id)
                    try await manager.addEntries(to: snapshotId, entries: entries)
                    let deltas = try await manager.replaceWorkingSetSubtree(
                        trackedPathId: trackedPathId,
                        rootPath: home,
                        entries: entries,
                        updatedAt: snapshot.createdAt
                    )
                    var totals: [GrowthCategory: Int64] = [:]
                    for entry in entries {
                        totals[GrowthCategory.categorize(path: entry.path, home: home), default: 0] += entry.sizeBytes
                    }
                    try await manager.replaceCategorySnapshots(snapshotId: snapshotId, totals: totals)
                    try await manager.markSnapshotComplete(id: snapshotId, entryCount: entries.count)
                    try await GrowthJournalService.shared.recordDeltas(
                        trackedPath: trackedPath,
                        deltas: deltas,
                        at: simulatedDay,
                        source: .scan,
                        observedSince: simulatedDay.addingTimeInterval(-86_400)
                    )
                }

                await DatabaseCleanupService.shared.performAutoCleanup()
                await DatabaseCleanupService.shared.pruneGrowthJournal(now: simulatedDay)
                series.append(try await self.stats(day: day + 1, treeFiles: tree.entries.count))
            }

            // Report.
            var report = "DB growth simulation: \(days) days x \(scansPerDay) scans, ~\(tree.entries.count) files\n"
            report += "day  fileMB  liveMB  freeMB  snapshots  snapEntries  paths  buckets  bucketDays  files\n"
            for point in series where [1, 2, 7, 14, 21, 30, 31, 45, 60, 75, 90].contains(point.day) {
                report += "\(point.day)  \(self.mb(point.fileBytes))  \(self.mb(point.liveBytes))  \(self.mb(point.freeBytes))  \(point.snapshots)  \(point.snapshotEntries)  \(point.paths)  \(point.journalBuckets)  \(point.journalDays)  \(point.treeFiles)\n"
            }
            print(report)
            let attachment = XCTAttachment(string: report)
            attachment.lifetime = .keepAlways
            self.add(attachment)

            let day30 = series[29], day45 = series[44], last = try XCTUnwrap(series.last)

            // Plateau: once retention is reached the file stops growing.
            XCTAssertLessThanOrEqual(
                Double(last.fileBytes), Double(day45.fileBytes) * 1.25 + 2_097_152,
                "DB kept growing after retention was reached (day 45 \(self.mb(day45.fileBytes)) MB -> day 90 \(self.mb(last.fileBytes)) MB)"
            )
            XCTAssertLessThanOrEqual(
                Double(last.liveBytes), Double(day45.liveBytes) * 1.15 + 1_048_576,
                "live data kept growing (day 45 \(self.mb(day45.liveBytes)) MB -> day 90 \(self.mb(last.liveBytes)) MB)"
            )
            // After the plateau, the 90-day file is not much bigger than day 30's.
            XCTAssertLessThanOrEqual(Double(last.fileBytes), Double(day30.fileBytes) * 1.6 + 2_097_152)
            // Free pages are reused rather than piling up.
            XCTAssertLessThanOrEqual(last.freeBytes, max(last.liveBytes, 4_194_304))

            // Retention rules hold row by row.
            XCTAssertLessThanOrEqual(last.snapshots, scansPerDay * (retention + 2), "snapshots outlive the retention window")
            XCTAssertLessThanOrEqual(last.journalDays, retention + 1, "journal keeps more days than the history window")
            XCTAssertLessThanOrEqual(
                last.snapshotEntries, last.treeFiles,
                "more than the newest scan's payload is retained per tracked path"
            )
            XCTAssertLessThanOrEqual(Double(last.paths), Double(last.treeFiles) * 1.05, "orphaned paths are not collected")

            // Day 90 is not materially larger than a stationary-state day.
            XCTAssertLessThanOrEqual(last.snapshots, series[59].snapshots + scansPerDay)
        }
    }
}
