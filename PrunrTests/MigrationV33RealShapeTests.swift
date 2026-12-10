import XCTest
import GRDB
@testable import Prunr

/// v32 -> v33 (`v33_developer_tool_caches`) on a database shaped like a real
/// install: thousands of paths in many deep directories, a classified working
/// set, category totals, snapshots and 30 days of journal history. Synthetic
/// paths only (the test host's isolated home).
final class MigrationV33RealShapeTests: PrunrTestCase {
    /// The migration classifies with the process home (`GrowthCategory.classify`
    /// default), which under the test host is an isolated temp directory, never
    /// the owner's home. The fixture's paths live under it.
    private let home = FileManager.default.homeDirectoryForCurrentUser.path

    // MARK: - Fixture

    private struct FixtureRow {
        let path: String
        let size: Int64
        /// The category the v32 app stored for this path.
        let legacyCategory: String
    }

    private static let toolCaches = ["ccache", "pip", "pnpm", "yarn", "Homebrew"]

    /// Deterministic, realistic mix: dev projects with deep node_modules trees,
    /// photos, downloads, and ~/Library/Caches with both tool caches (which v33
    /// moves) and app caches (which must stay).
    private func makeRows() -> [FixtureRow] {
        var rows: [FixtureRow] = []
        func add(_ path: String, _ size: Int64, legacy: String? = nil) {
            let category = legacy ?? GrowthCategory.classify(path: path, home: home).0.rawValue
            rows.append(FixtureRow(path: path, size: size, legacyCategory: category))
        }
        for project in 0..<40 {
            let root = "\(home)/dev/proj-\(project)"
            add("\(root)/README.md", 2_048)
            add("\(root)/src/main/kotlin/com/example/app\(project)/Main.kt", 12_000)
            for pkg in 0..<12 {
                let base = "\(root)/node_modules/pkg-\(pkg)/lib/internal/deep/nested/dir"
                add("\(base)/index.js", Int64(10_000 + pkg))
                add("\(base)/util.js", Int64(5_000 + pkg))
                add("\(root)/node_modules/pkg-\(pkg)/package.json", 900)
            }
            add("\(root)/target/debug/deps/libapp\(project).rlib", Int64(40_000_000 + project))
        }
        for index in 0..<150 {
            add("\(home)/Pictures/2026/\(index % 12 + 1)/IMG_\(index).heic", Int64(3_000_000 + index))
        }
        for index in 0..<30 {
            add("\(home)/Downloads/archive-\(index).zip", Int64(50_000_000 + index))
        }
        for tool in Self.toolCaches {
            for index in 0..<60 {
                // v32 filed these under App data & Caches.
                add(
                    "\(home)/Library/Caches/\(tool)/v2/objects/\(index % 10)/blob-\(index)",
                    Int64(100_000 + index),
                    legacy: GrowthCategory.cachesAndSystem.rawValue
                )
            }
        }
        for app in ["com.spotify.client", "com.apple.Safari", "Google"] {
            for index in 0..<50 {
                add(
                    "\(home)/Library/Caches/\(app)/Cache/f_\(index)",
                    Int64(70_000 + index),
                    legacy: GrowthCategory.cachesAndSystem.rawValue
                )
            }
        }
        return rows
    }

    private let trackedPathId = "00000000-0000-0000-0000-00000000A001"
    private let journalDays = 30

    /// Writes the fixture into a database that has only v1...v32 applied.
    private func buildV32Database(at path: String, rows: [FixtureRow]) throws {
        let queue = try DatabaseQueue(path: path)
        try DatabaseManager.makeMigrator().migrate(queue, upTo: DatabaseManager.classificationCodesMigrationIdentifier)
        let now = Date()
        try queue.write { db in
            try db.execute(
                sql: "INSERT INTO workingSetTrackedPath (key, trackedPathId, updatedAt) VALUES (1, ?, ?)",
                arguments: [trackedPathId, now]
            )
            var categoryTotals: [String: Int64] = [:]
            for (index, row) in rows.enumerated() {
                let pathId = Int64(index + 1)
                try DatabaseManager.insertPath(row.path, id: pathId, db: db)
                try db.execute(
                    sql: """
                        INSERT INTO pathClassification (pathId, category, subcategory)
                        VALUES (?, \(DatabaseManager.classificationCodeSQL), \(DatabaseManager.classificationCodeSQL))
                        """,
                    arguments: [pathId, row.legacyCategory, ""]
                )
                try db.execute(
                    sql: "INSERT INTO workingSetEntry (trackedPathKey, pathId, sizeBytes) VALUES (1, ?, ?)",
                    arguments: [pathId, row.size]
                )
                categoryTotals[row.legacyCategory, default: 0] += row.size
            }
            for (category, total) in categoryTotals {
                try db.execute(
                    sql: "INSERT INTO workingSetCategoryTotal (trackedPathId, category, totalBytes, updatedAt) VALUES (?, ?, ?, ?)",
                    arguments: [trackedPathId, category, total, now]
                )
            }
            try db.execute(
                sql: "INSERT INTO workingSetIndexState (trackedPathId, state) VALUES (?, ?)",
                arguments: [trackedPathId, DatabaseManager.DrilldownIndexState.ready.rawValue]
            )
            // Two snapshots: the old one trimmed, the newest carrying the payload.
            for snapshot in 0..<2 {
                try db.execute(
                    sql: "INSERT INTO snapshot (trackedPathId, createdAt, lifecycle) VALUES (?, ?, 'complete')",
                    arguments: [trackedPathId, now.addingTimeInterval(TimeInterval(-86_400 * (1 - snapshot)))]
                )
                let snapshotId = db.lastInsertedRowID
                for (category, total) in categoryTotals {
                    try db.execute(
                        sql: "INSERT INTO categorySnapshot (snapshotId, category, totalBytes) VALUES (?, ?, ?)",
                        arguments: [snapshotId, category, total]
                    )
                }
                if snapshot == 1 {
                    for (index, row) in rows.enumerated() {
                        try db.execute(
                            sql: "INSERT INTO snapshotEntry (snapshotId, pathId, sizeBytes) VALUES (?, ?, ?)",
                            arguments: [snapshotId, index + 1, row.size]
                        )
                    }
                }
            }
            // Journal history: 30 days, several categories, mixed signs and sources.
            for day in 0..<journalDays {
                let bucketStart = Calendar.current.startOfDay(for: now.addingTimeInterval(TimeInterval(-86_400 * day)))
                for (offset, category) in ["developer", "cachesAndSystem", "mediaAndDocuments", "downloads"].enumerated() {
                    let delta = Int64((day % 5 - 2) * 1_000_000 * (offset + 1))
                    try db.execute(
                        sql: """
                            INSERT INTO growthJournalBucket
                            (trackedPathId, bucketStart, category, subcategory, deltaBytes, unitKey, source)
                            VALUES (?, ?, ?, '', ?, ?, ?)
                            """,
                        arguments: [trackedPathId, bucketStart, category, delta, "place|\(home)/dev/proj-\(day % 40)", day % 3 == 0 ? "scan" : "watch"]
                    )
                }
            }
        }
        try queue.close()
    }

    // MARK: - Snapshot of everything v33 must not change

    private struct Counts: Equatable {
        var paths = 0, dirs = 0, workingSetEntries = 0, snapshots = 0, snapshotEntries = 0
        var categorySnapshots = 0, journalBuckets = 0
        var workingSetBytes: Int64 = 0, journalBytes: Int64 = 0, snapshotEntryBytes: Int64 = 0
        var pathNames: Int64 = 0
    }

    private func counts(_ db: Database) throws -> Counts {
        func int(_ sql: String) throws -> Int { try Int.fetchOne(db, sql: sql) ?? 0 }
        func big(_ sql: String) throws -> Int64 { try Int64.fetchOne(db, sql: sql) ?? 0 }
        return Counts(
            paths: try int("SELECT COUNT(*) FROM paths"),
            dirs: try int("SELECT COUNT(*) FROM dirs"),
            workingSetEntries: try int("SELECT COUNT(*) FROM workingSetEntry"),
            snapshots: try int("SELECT COUNT(*) FROM snapshot"),
            snapshotEntries: try int("SELECT COUNT(*) FROM snapshotEntry"),
            categorySnapshots: try int("SELECT COUNT(*) FROM categorySnapshot"),
            journalBuckets: try int("SELECT COUNT(*) FROM growthJournalBucket"),
            workingSetBytes: try big("SELECT COALESCE(SUM(sizeBytes), 0) FROM workingSetEntry"),
            journalBytes: try big("SELECT COALESCE(SUM(deltaBytes), 0) FROM growthJournalBucket"),
            snapshotEntryBytes: try big("SELECT COALESCE(SUM(sizeBytes), 0) FROM snapshotEntry"),
            pathNames: try big("SELECT COALESCE(SUM(LENGTH(name)), 0) FROM paths")
        )
    }

    private func categoriesByPath(_ db: Database) throws -> [String: String] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT d.path || p.name AS path, \(DatabaseManager.classificationNameSQL("pc.category")) AS category
            FROM pathClassification pc
            JOIN paths p ON p.id = pc.pathId
            JOIN dirs d ON d.id = p.dirId
            """)
        return Dictionary(uniqueKeysWithValues: rows.map { (($0["path"] as String), ($0["category"] as String)) })
    }

    private func assertV33Invariants(_ queue: DatabaseQueue, rows: [FixtureRow], before: Counts, file: StaticString = #filePath, line: UInt = #line) throws {
        try queue.read { db in
            // Nothing lost, nothing resized, history untouched.
            XCTAssertEqual(try counts(db), before, "v33 must not add, drop or resize rows", file: file, line: line)
            XCTAssertEqual(before.journalBuckets, journalDays * 4, file: file, line: line)

            // Every path now carries the current classifier's category; tool
            // caches moved to developer, app caches stayed.
            let categories = try categoriesByPath(db)
            XCTAssertEqual(categories.count, rows.count, file: file, line: line)
            var moved = 0
            for row in rows {
                if row.path.contains("/Library/Caches/") {
                    let tool = row.path.components(separatedBy: "/Library/Caches/")[1].components(separatedBy: "/")[0]
                    if Self.toolCaches.contains(tool) {
                        XCTAssertEqual(categories[row.path], "developer", row.path, file: file, line: line)
                        moved += 1
                    } else {
                        XCTAssertEqual(categories[row.path], "cachesAndSystem", row.path, file: file, line: line)
                    }
                } else {
                    XCTAssertEqual(categories[row.path], row.legacyCategory, "untouched path changed: \(row.path)", file: file, line: line)
                }
            }
            XCTAssertEqual(moved, Self.toolCaches.count * 60, file: file, line: line)

            // Category totals were rebuilt from the working set: they match the
            // classification, sum to the working set, and carry no empty rows.
            var expectedTotals: [String: Int64] = [:]
            for row in rows { expectedTotals[categories[row.path] ?? "?", default: 0] += row.size }
            let totals = Dictionary(uniqueKeysWithValues: try Row.fetchAll(
                db, sql: "SELECT category, totalBytes FROM workingSetCategoryTotal WHERE trackedPathId = ?",
                arguments: [trackedPathId]
            ).map { (($0["category"] as String), ($0["totalBytes"] as Int64)) })
            XCTAssertEqual(totals, expectedTotals, file: file, line: line)
            XCTAssertEqual(totals.values.reduce(0, +), before.workingSetBytes, file: file, line: line)
            XCTAssertTrue(totals.values.allSatisfy { $0 > 0 }, file: file, line: line)

            // The drilldown index must rebuild against the new categories.
            XCTAssertEqual(
                try String.fetchOne(db, sql: "SELECT state FROM workingSetIndexState WHERE trackedPathId = ?", arguments: [trackedPathId]),
                DatabaseManager.DrilldownIndexState.building.rawValue, file: file, line: line
            )

            // Schema integrity.
            XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count, 0, file: file, line: line)
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA integrity_check"), "ok", file: file, line: line)
            let names = try Set(String.fetchAll(db, sql: "SELECT name FROM classificationName"))
            XCTAssertTrue(names.isSuperset(of: DatabaseManager.classificationNames), file: file, line: line)
            XCTAssertEqual(
                try String.fetchAll(db, sql: "SELECT category FROM pathClassification WHERE typeof(category) != 'integer'"), [],
                file: file, line: line
            )
        }
    }

    // MARK: - Tests

    func testV32DatabaseMigratesToV33KeepingEverythingAndRetaggingToolCaches() throws {
        let directory = try createTrackedPathDirectory(named: "PrunrV33RealShape")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("prunr.sqlite").path
        let rows = makeRows()
        XCTAssertGreaterThan(rows.count, 1_800)
        try buildV32Database(at: path, rows: rows)

        let queue = try DatabaseQueue(path: path)
        let before = try queue.read { db -> Counts in
            let applied = try DatabaseManager.makeMigrator().appliedIdentifiers(db)
            XCTAssertTrue(applied.contains(DatabaseManager.classificationCodesMigrationIdentifier))
            XCTAssertFalse(applied.contains(DatabaseManager.developerToolCachesMigrationIdentifier))
            return try counts(db)
        }

        try DatabaseManager.makeMigrator().migrate(queue)

        try assertV33Invariants(queue, rows: rows, before: before)
        try queue.read { db in
            let applied = try DatabaseManager.makeMigrator().appliedIdentifiers(db)
            XCTAssertTrue(applied.contains(DatabaseManager.developerToolCachesMigrationIdentifier))
        }
    }

    func testRunningTheMigrationsAgainIsANoOp() throws {
        let directory = try createTrackedPathDirectory(named: "PrunrV33Idempotent")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("prunr.sqlite").path
        let rows = makeRows()
        try buildV32Database(at: path, rows: rows)
        let queue = try DatabaseQueue(path: path)
        try DatabaseManager.makeMigrator().migrate(queue)

        // A second launch re-reads state the first launch left; if the user's
        // drilldown index already finished rebuilding it must stay ready.
        try queue.write { db in
            try db.execute(
                sql: "UPDATE workingSetIndexState SET state = ? WHERE trackedPathId = ?",
                arguments: [DatabaseManager.DrilldownIndexState.ready.rawValue, trackedPathId]
            )
        }
        let afterFirst = try queue.read { db in (try counts(db), try categoriesByPath(db)) }
        try DatabaseManager.makeMigrator().migrate(queue)
        let afterSecond = try queue.read { db in (try counts(db), try categoriesByPath(db)) }
        XCTAssertEqual(afterFirst.0, afterSecond.0)
        XCTAssertEqual(afterFirst.1, afterSecond.1)
        try queue.read { db in
            XCTAssertEqual(
                try String.fetchOne(db, sql: "SELECT state FROM workingSetIndexState WHERE trackedPathId = ?", arguments: [trackedPathId]),
                DatabaseManager.DrilldownIndexState.ready.rawValue
            )
        }
    }

    func testAppStartupPathMigratesTheV32File() throws {
        let directory = try createTrackedPathDirectory(named: "PrunrV33Startup")
        defer {
            try? DatabaseManager.shared.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let path = directory.appendingPathComponent("prunr.sqlite").path
        let rows = makeRows()
        try buildV32Database(at: path, rows: rows)
        let queue = try DatabaseQueue(path: path)
        let before = try queue.read { db in try counts(db) }
        try queue.close()

        // The real launch path: heavy-migration planning, headroom check,
        // custom SQL functions, staging cleanup.
        try DatabaseManager.shared.initialize(at: path)

        let pool = try XCTUnwrap(DatabaseManager.shared.dbPool)
        try pool.read { db in
            XCTAssertEqual(try self.counts(db), before)
            let applied = try DatabaseManager.makeMigrator().appliedIdentifiers(db)
            XCTAssertTrue(applied.contains(DatabaseManager.developerToolCachesMigrationIdentifier))
            XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count, 0)
            let developerBytes = try Int64.fetchOne(
                db,
                sql: "SELECT totalBytes FROM workingSetCategoryTotal WHERE trackedPathId = ? AND category = 'developer'",
                arguments: [self.trackedPathId]
            ) ?? 0
            let toolCacheBytes = rows
                .filter { row in Self.toolCaches.contains { row.path.contains("/Library/Caches/\($0)/") } }
                .reduce(Int64(0)) { $0 + $1.size }
            let legacyDeveloperBytes = rows.filter { $0.legacyCategory == "developer" }.reduce(Int64(0)) { $0 + $1.size }
            XCTAssertEqual(developerBytes, legacyDeveloperBytes + toolCacheBytes)
        }
    }

    func testMigrationLeavesADatabaseWithNoToolCachesUntouched() throws {
        let directory = try createTrackedPathDirectory(named: "PrunrV33NoCaches")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("prunr.sqlite").path
        let rows = makeRows().filter { row in !Self.toolCaches.contains { row.path.contains("/Library/Caches/\($0)/") } }
        try buildV32Database(at: path, rows: rows)
        let queue = try DatabaseQueue(path: path)
        let totalsBefore = try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT category, totalBytes FROM workingSetCategoryTotal ORDER BY category").map { ($0["category"] as String, $0["totalBytes"] as Int64) }
                .map { "\($0.0)=\($0.1)" }
        }
        try DatabaseManager.makeMigrator().migrate(queue)
        try queue.read { db in
            // `changed == 0` returns early: totals and index state stay as they were.
            let totalsAfter = try Row.fetchAll(db, sql: "SELECT category, totalBytes FROM workingSetCategoryTotal ORDER BY category").map { ($0["category"] as String, $0["totalBytes"] as Int64) }
                .map { "\($0.0)=\($0.1)" }
            XCTAssertEqual(totalsAfter, totalsBefore)
            XCTAssertEqual(
                try String.fetchOne(db, sql: "SELECT state FROM workingSetIndexState WHERE trackedPathId = ?", arguments: [trackedPathId]),
                DatabaseManager.DrilldownIndexState.ready.rawValue
            )
        }
    }
}
