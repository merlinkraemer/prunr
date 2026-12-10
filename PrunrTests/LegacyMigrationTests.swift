import XCTest
import GRDB
@testable import Prunr

/// Data-rewriting legacy migrations (B11): v7 path dedup (table rebuild), v9 orphan
/// cleanup, v10 path normalization (merges rows), v12/v13 category snapshot resets.
/// Each test migrates a fixture DB to the version just before, seeds old-shaped rows,
/// then migrates through the rewriter and asserts what survived. Synthetic paths only.
final class LegacyMigrationTests: XCTestCase {

    private func makeQueue() throws -> (DatabaseQueue, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrunrLegacyMigration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let queue = try DatabaseQueue(path: directory.appendingPathComponent("prunr.sqlite").path)
        return (queue, directory)
    }

    private func insertSnapshot(_ db: Database, id: Int64) throws {
        try db.execute(
            sql: "INSERT INTO snapshot (id, createdAt, trackedPathId) VALUES (?, ?, ?)",
            arguments: [id, Date(), "tp-1"]
        )
    }

    // MARK: - v7 path dedup

    func testV7PathDedupKeepsEveryEntryAndSharesPathRows() throws {
        let (queue, directory) = try makeQueue()
        defer { try? FileManager.default.removeItem(at: directory) }
        let migrator = DatabaseManager.makeMigrator()
        try migrator.migrate(queue, upTo: "v6_add_nocase_delta_index")

        // Same two paths in two snapshots, plus one path only in the second.
        try queue.write { db in
            try insertSnapshot(db, id: 1)
            try insertSnapshot(db, id: 2)
            for (snapshotId, path, size) in [
                (1, "/Users/tester/a.bin", 100), (1, "/Users/tester/b.bin", 200),
                (2, "/Users/tester/a.bin", 150), (2, "/Users/tester/b.bin", 200),
                (2, "/Users/tester/c.bin", 50),
            ] as [(Int, String, Int)] {
                try db.execute(
                    sql: "INSERT INTO snapshotEntry (snapshotId, path, sizeBytes) VALUES (?, ?, ?)",
                    arguments: [snapshotId, path, size]
                )
            }
        }

        try migrator.migrate(queue, upTo: "v7_path_dedup")

        try queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM snapshotEntry"), 5)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM paths"), 3)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT SUM(sizeBytes) FROM snapshotEntry"), 700)
            let columns = try db.columns(in: "snapshotEntry").map(\.name)
            XCTAssertTrue(columns.contains("pathId"))
            XCTAssertFalse(columns.contains("path"))
            let resolved = try Row.fetchAll(db, sql: """
                SELECT se.snapshotId AS s, p.path AS path, se.sizeBytes AS size
                FROM snapshotEntry se JOIN paths p ON p.id = se.pathId
                ORDER BY se.snapshotId, p.path
                """).map { "\($0["s"] as Int64):\($0["path"] as String):\($0["size"] as Int64)" }
            XCTAssertEqual(resolved, [
                "1:/Users/tester/a.bin:100", "1:/Users/tester/b.bin:200",
                "2:/Users/tester/a.bin:150", "2:/Users/tester/b.bin:200", "2:/Users/tester/c.bin:50",
            ])
            XCTAssertNil(try Row.fetchOne(db, sql: "PRAGMA foreign_key_check"))
        }
    }

    // MARK: - v9 orphan cleanup

    func testV9DeletesOrphanedEntriesAndKeepsValidOnes() throws {
        let (queue, directory) = try makeQueue()
        defer { try? FileManager.default.removeItem(at: directory) }
        let migrator = DatabaseManager.makeMigrator()
        try migrator.migrate(queue, upTo: "v8_add_free_bytes")

        // Foreign keys were not enforced in old alphas, so orphans exist in the wild.
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "INSERT INTO snapshot (id, createdAt, trackedPathId) VALUES (1, ?, 'tp-1')", arguments: [Date()])
            try db.execute(sql: "INSERT INTO paths (id, path) VALUES (1, '/Users/tester/a.bin'), (2, '/Users/tester/gone.bin')")
            try db.execute(sql: """
                INSERT INTO snapshotEntry (snapshotId, pathId, sizeBytes)
                VALUES (1, 1, 10), (99, 2, 20), (99, 1, 30)
                """)
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }

        try migrator.migrate(queue, upTo: "v9_cleanup_orphaned_entries")

        try queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM snapshotEntry"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT sizeBytes FROM snapshotEntry"), 10)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM snapshot"), 1)
        }
    }

    // MARK: - v10 normalize paths

    func testV10MergesTrailingSlashAndCaseVariantsAndRepointsEntries() throws {
        let (queue, directory) = try makeQueue()
        defer { try? FileManager.default.removeItem(at: directory) }
        let migrator = DatabaseManager.makeMigrator()
        try migrator.migrate(queue, upTo: "v9_cleanup_orphaned_entries")

        try queue.write { db in
            try insertSnapshot(db, id: 1)
            // Variants: trailing slash, different case; plus root and an unrelated path.
            let paths = [
                (1, "/Users/tester/Docs"), (2, "/Users/tester/Docs/"), (3, "/Users/tester/docs"),
                (4, "/"), (5, "/Users/tester/other.bin"),
            ]
            for (id, path) in paths {
                try db.execute(sql: "INSERT INTO paths (id, path) VALUES (?, ?)", arguments: [id, path])
            }
            for (pathId, size) in [(1, 10), (2, 20), (3, 30), (4, 1), (5, 5)] {
                try db.execute(
                    sql: "INSERT INTO snapshotEntry (snapshotId, pathId, sizeBytes) VALUES (1, ?, ?)",
                    arguments: [pathId, size]
                )
            }
        }

        try migrator.migrate(queue, upTo: "v10_normalize_paths_nocase")

        try queue.read { db in
            // 5 path rows collapse to 3 distinct normalized paths (Docs variants merge).
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM paths"), 3)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM paths WHERE path = '/'"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM paths WHERE path LIKE '%/'  AND path <> '/'"), 0)
            // No entry may dangle after the repoint.
            XCTAssertEqual(try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM snapshotEntry se
                LEFT JOIN paths p ON p.id = se.pathId WHERE p.id IS NULL
                """), 0)
            // Characterization: rows are not collapsed, so merged variants become
            // duplicate (snapshotId, pathId) entries and their sizes still sum.
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM snapshotEntry"), 5)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT SUM(sizeBytes) FROM snapshotEntry"), 66)
            let docsEntries = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM snapshotEntry se JOIN paths p ON p.id = se.pathId
                WHERE p.path = '/Users/tester/Docs'
                """)
            print("MIGRATION v10 duplicate entries for one merged path in one snapshot: \(docsEntries ?? -1)")
            XCTAssertEqual(docsEntries, 3)
        }
    }

    // MARK: - v12 / v13 category snapshot resets

    func testV12V13ClearCategorySnapshotWhenAnyLegacyCategoryPresent() throws {
        let (queue, directory) = try makeQueue()
        defer { try? FileManager.default.removeItem(at: directory) }
        let migrator = DatabaseManager.makeMigrator()
        try migrator.migrate(queue, upTo: "v11_add_category_snapshot")
        let valid = try XCTUnwrap(GrowthCategory.allCases.first).rawValue

        try queue.write { db in
            try insertSnapshot(db, id: 1)
            for (category, total) in [(valid, 100), ("legacyRenamedCategory", 50)] {
                try db.execute(
                    sql: "INSERT INTO categorySnapshot (snapshotId, category, totalBytes) VALUES (1, ?, ?)",
                    arguments: [category, total]
                )
            }
        }

        try migrator.migrate(queue, upTo: "v13_cleanup_invalid_category_snapshot_rows")

        try queue.read { db in
            // Documented behavior: one invalid row wipes the whole table (derived data).
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM categorySnapshot"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM snapshot"), 1)
        }
    }

    func testV12V13KeepCategorySnapshotWhenAllCategoriesValid() throws {
        let (queue, directory) = try makeQueue()
        defer { try? FileManager.default.removeItem(at: directory) }
        let migrator = DatabaseManager.makeMigrator()
        try migrator.migrate(queue, upTo: "v11_add_category_snapshot")

        try queue.write { db in
            try insertSnapshot(db, id: 1)
            for (index, category) in GrowthCategory.allCases.enumerated() {
                try db.execute(
                    sql: "INSERT INTO categorySnapshot (snapshotId, category, totalBytes) VALUES (1, ?, ?)",
                    arguments: [category.rawValue, index + 1]
                )
            }
        }

        try migrator.migrate(queue, upTo: "v13_cleanup_invalid_category_snapshot_rows")

        try queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM categorySnapshot"), GrowthCategory.allCases.count)
        }
    }

    // MARK: - Whole chain from the oldest shape

    func testFullChainFromV6ShapeKeepsEntriesAndPassesIntegrityChecks() throws {
        let (queue, directory) = try makeQueue()
        defer { try? FileManager.default.removeItem(at: directory) }
        let migrator = DatabaseManager.makeMigrator()
        try migrator.migrate(queue, upTo: "v6_add_nocase_delta_index")

        try queue.write { db in
            try insertSnapshot(db, id: 1)
            for (path, size) in [("/Users/tester/a.bin", 100), ("/Users/tester/dir/", 5), ("/Users/tester/DIR", 6)] as [(String, Int)] {
                try db.execute(
                    sql: "INSERT INTO snapshotEntry (snapshotId, path, sizeBytes) VALUES (1, ?, ?)",
                    arguments: [path, size]
                )
            }
        }

        try migrator.migrate(queue)

        try queue.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA integrity_check"), "ok")
            XCTAssertNil(try Row.fetchOne(db, sql: "PRAGMA foreign_key_check"))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM snapshotEntry"), 3)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM paths"), 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT SUM(sizeBytes) FROM snapshotEntry"), 111)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM snapshot"), 1)
        }
    }
}
