import Foundation
import GRDB
import OSLog

/// Manages the SQLite database connection and migrations
final class DatabaseManager {
    /// Shared singleton instance
    static let shared = DatabaseManager()

    /// The database connection pool
    private(set) var dbPool: DatabasePool?

    /// The path to the database file
    private(set) var databasePath: String?

    private init() {}

    /// Initialize the database at the standard Application Support location.
    func initialize() throws {
        let fileManager = FileManager.default

        guard let appSupportURL = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw DatabaseError.directoryNotFound
        }

        let dbPath = appSupportURL
            .appendingPathComponent("Prunr", isDirectory: true)
            .appendingPathComponent("prunr.db")
            .path

        try initialize(at: dbPath)
    }

    /// Initialize the database at an explicit SQLite file path.
    func initialize(at dbPath: String) throws {
        let fileManager = FileManager.default
        let dbURL = URL(fileURLWithPath: dbPath)

        if let existingPool = dbPool {
            try existingPool.close()
            dbPool = nil
        }

        try fileManager.createDirectory(
            at: dbURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        databasePath = dbURL.path

        if !fileManager.fileExists(atPath: dbURL.path) {
            try Self.createIncrementalAutoVacuumFile(at: dbURL.path)
        }

        var config = Configuration()
        config.busyMode = .timeout(10)
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            // Registered on every pool connection: journal writes group by it.
            db.add(function: DatabaseManager.unitKeyFunction)
            db.add(function: DatabaseManager.ownerGroupFunction)
        }

        dbPool = try DatabasePool(path: dbURL.path, configuration: config)
        let appliedBefore = try dbPool?.read { db in
            try Self.makeMigrator().appliedIdentifiers(db)
        } ?? []
        let historyResets = [Self.drilldownIndexMigrationIdentifier, Self.ownerUnitsMigrationIdentifier]
        try runMigrations()
        if !appliedBefore.isEmpty, !historyResets.allSatisfy(appliedBefore.contains) {
            HistoryStart.restart(at: Date())
        }
        do {
            try clearWorkingSetRefreshStagingSynchronously()
        } catch {
            // Leftovers of an interrupted refresh are never read again, so a full
            // disk must not keep the history from opening. The next launch retries.
            Logger.database.error("Could not clear leftover refresh rows: \(error.localizedDescription, privacy: .public)")
        }
        PrunrInternalPaths.refreshCache()
    }

    func close() throws {
        if let dbPool {
            try dbPool.close()
            self.dbPool = nil
        }
        databasePath = nil
        PrunrInternalPaths.refreshCache()
    }

    private func clearWorkingSetRefreshStagingSynchronously(sessionId: String? = nil) throws {
        guard let dbPool else {
            throw DatabaseError.notInitialized
        }

        try dbPool.write { db in
            try Self.clearWorkingSetRefreshStagingRows(sessionId: sessionId, db: db)
        }
    }

    private static func createIncrementalAutoVacuumFile(at path: String) throws {
        let queue = try DatabaseQueue(path: path)
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL")
            try db.execute(sql: "VACUUM")
        }
        try queue.close()
    }

    /// `prunr_unit(path)`: the persisted unit key for a path (`UnitResolver`).
    /// Pure, so SQLite may cache results within a statement.
    static let unitKeyFunction = DatabaseFunction("prunr_unit", argumentCount: 1, pure: true) { values in
        guard let path = String.fromDatabaseValue(values[0]) else { return nil }
        return UnitResolver.resolve(path: path)
    }

    /// Run database migrations using GRDB's DatabaseMigrator
    private func runMigrations() throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let migrator = Self.makeMigrator()
        let applied = try dbPool.read { db in try migrator.appliedIdentifiers(db) }
        let pendingHeavy = Self.heavyMigrationIdentifiers.filter { !applied.contains($0) }
        if !applied.isEmpty, !pendingHeavy.isEmpty, let databasePath {
            try Self.ensureMigrationHeadroom(databasePath: databasePath)
        }
        for identifier in pendingHeavy {
            try migrator.migrate(dbPool, upTo: identifier)
            try Self.checkpointAfterMigration(dbPool)
        }
        try migrator.migrate(dbPool)
        try dbPool.write { db in
            try Self.insertClassificationNames(db)
        }
    }

    static let migrationHeadroomCapBytes: Int64 = 8 * 1024 * 1024 * 1024

    static func migrationHeadroomRequirement(databaseBytes: Int64) -> Int64 {
        min(databaseBytes + databaseBytes / 2, migrationHeadroomCapBytes)
    }

    static func ensureMigrationHeadroom(databasePath: String) throws {
        let databaseURL = URL(fileURLWithPath: databasePath)
        let attributes = try? FileManager.default.attributesOfItem(atPath: databasePath)
        let databaseBytes = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let required = migrationHeadroomRequirement(databaseBytes: databaseBytes)
        let values = try? databaseURL.deletingLastPathComponent()
            .resourceValues(forKeys: [.volumeAvailableCapacityKey])
        guard let available = values?.volumeAvailableCapacity.map({ Int64($0) }) else { return }
        guard available >= required else {
            throw DatabaseError.insufficientDiskForMigration(required: required, available: available)
        }
    }

    @discardableResult
    static func checkpointAfterMigration(_ writer: any DatabaseWriter) throws -> Bool {
        try writer.writeWithoutTransaction { db in
            try Int.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)") == 0
        }
    }

    /// The full migration list. Exposed so tests can migrate a fixture database
    /// up to an older version, seed legacy rows, and then finish the migration.
    static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        // Migration v1: Create initial schema
        migrator.registerMigration("v1_initial_schema") { db in
            // Create snapshot table
            try db.create(table: "snapshot") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("createdAt", .datetime).notNull()
            }

            // Create snapshotEntry table
            try db.create(table: "snapshotEntry") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("snapshotId", .integer)
                    .notNull()
                    .references("snapshot", onDelete: .cascade)
                t.column("path", .text).notNull()
                t.column("sizeBytes", .integer).notNull()
            }

            // Index for faster lookups by snapshot (for delta calculations)
            try db.create(index: "idx_snapshotEntry_snapshotId", on: "snapshotEntry", columns: ["snapshotId"])

            // Index for faster path lookups (for drill-down operations)
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_snapshotEntry_path
                ON snapshotEntry(path)
                """)
        }

        // Migration v2: Add trackedPathId to snapshot table
        migrator.registerMigration("v2_add_tracked_path_id") { db in
            // Add trackedPathId column (nullable for existing rows)
            try db.alter(table: "snapshot") { t in
                t.add(column: "trackedPathId", .text).defaults(to: "")
            }

            // Create index for faster lookups by trackedPathId
            try db.create(index: "idx_snapshot_trackedPathId", on: "snapshot", columns: ["trackedPathId"])
        }

        // Migration v3: Add index on path column for faster queries
        migrator.registerMigration("v3_add_path_index") { db in
            // Databases created after v1 already have this index.
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_snapshotEntry_path
                ON snapshotEntry(path)
                """)
        }

        // Migration v4: Add composite index for delta query optimization
        migrator.registerMigration("v4_add_composite_index") { db in
            // Composite index on (snapshotId, path) speeds up calculateDeltas query
            // which joins on both columns (lines 256-284)
            try db.create(index: "idx_snapshotEntry_snapshotId_path", on: "snapshotEntry", columns: ["snapshotId", "path"])
        }

        // Migration v5: Drop redundant path index to save space
        // The composite index (snapshotId, path) is sufficient for our queries
        migrator.registerMigration("v5_drop_redundant_path_index") { db in
            // Drop the standalone path index which was taking ~286MB
            // The composite index covers our query patterns:
            // - calculateDeltas uses: WHERE snapshotId = ? AND path matching
            // - fetchEntries uses: WHERE snapshotId = ? ORDER BY path
            try db.drop(index: "idx_snapshotEntry_path")
        }

        // Migration v6: Add NOCASE composite index for delta joins
        migrator.registerMigration("v6_add_nocase_delta_index") { db in
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_snapshotEntry_snapshotId_path_nocase
                ON snapshotEntry(snapshotId, path COLLATE NOCASE)
                """)
        }

        // Migration v7: Deduplicate paths into separate table
        migrator.registerMigration("v7_path_dedup") { db in
            let columns = try db.columns(in: "snapshotEntry")
            let hasPathColumn = columns.contains { $0.name.lowercased() == "path" }
            if !hasPathColumn {
                return
            }

            try db.create(table: "paths", ifNotExists: true) { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("path", .text).notNull().unique()
            }

            try db.execute(sql: "INSERT OR IGNORE INTO paths(path) SELECT DISTINCT path FROM snapshotEntry")

            try db.create(table: "snapshotEntry_new") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("snapshotId", .integer)
                    .notNull()
                    .references("snapshot", onDelete: .cascade)
                t.column("pathId", .integer)
                    .notNull()
                    .references("paths", onDelete: .cascade)
                t.column("sizeBytes", .integer).notNull()
            }

            try db.execute(sql: """
                INSERT INTO snapshotEntry_new (id, snapshotId, pathId, sizeBytes)
                SELECT se.id, se.snapshotId, p.id, se.sizeBytes
                FROM snapshotEntry se
                JOIN paths p ON p.path = se.path
                """)

            try db.execute(sql: "DROP TABLE snapshotEntry")
            try db.execute(sql: "ALTER TABLE snapshotEntry_new RENAME TO snapshotEntry")

            try db.execute(sql: "DROP INDEX IF EXISTS idx_snapshotEntry_snapshotId_path")
            try db.execute(sql: "DROP INDEX IF EXISTS idx_snapshotEntry_snapshotId_path_nocase")
            try db.execute(sql: "DROP INDEX IF EXISTS idx_snapshotEntry_path")

            try db.create(index: "idx_snapshotEntry_snapshotId", on: "snapshotEntry", columns: ["snapshotId"])
            try db.create(index: "idx_snapshotEntry_snapshotId_pathId", on: "snapshotEntry", columns: ["snapshotId", "pathId"])
        }

        // Migration v8: Add freeBytes column to snapshot table
        migrator.registerMigration("v8_add_free_bytes") { db in
            try db.alter(table: "snapshot") { t in
                t.add(column: "freeBytes", .integer)
            }
        }

        // Migration v9: Clean up orphaned entries (foreign keys weren't enabled before)
        // NOTE: VACUUM removed - it's too slow on large databases and not critical
        migrator.registerMigration("v9_cleanup_orphaned_entries") { db in
            // Delete entries that reference non-existent snapshots
            try db.execute(sql: """
                DELETE FROM snapshotEntry
                WHERE snapshotId NOT IN (SELECT id FROM snapshot)
                """)
            // VACUUM skipped - too slow on large databases (can take hours on 1GB+ DBs)
            // Space will be reclaimed naturally through normal operations
        }

        // Migration v10: Normalize paths and add COLLATE NOCASE for case-insensitive uniqueness
        migrator.registerMigration("v10_normalize_paths_nocase") { db in
            // Create new paths table with COLLATE NOCASE on the unique constraint
            try db.create(table: "paths_new", ifNotExists: true) { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("path", .text).notNull().unique(onConflict: .ignore).collate(.nocase)
            }

            // Migrate data with normalized paths
            // Normalization: remove trailing slash (unless it's just "/")
            try db.execute(sql: """
                INSERT OR IGNORE INTO paths_new (path)
                SELECT CASE
                    WHEN path = '/' THEN path
                    ELSE RTRIM(path, '/')
                END
                FROM paths
                """)

            // Update snapshotEntry to reference new path IDs
            // First, map old path IDs to new ones
            try db.execute(sql: """
                UPDATE snapshotEntry
                SET pathId = (
                    SELECT pnew.id
                    FROM paths pold
                    JOIN paths_new pnew ON (
                        CASE
                            WHEN pold.path = '/' THEN pold.path
                            ELSE RTRIM(pold.path, '/')
                        END = pnew.path
                    )
                    WHERE pold.id = snapshotEntry.pathId
                )
                """)

            // Drop old table and rename new one
            try db.execute(sql: "DROP TABLE paths")
            try db.execute(sql: "ALTER TABLE paths_new RENAME TO paths")
        }

        // Migration v11: Add categorySnapshot table for per-category size history
        migrator.registerMigration("v11_add_category_snapshot") { db in
            // Create categorySnapshot table for aggregated category totals per snapshot
            try db.create(table: "categorySnapshot") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("snapshotId", .integer)
                    .notNull()
                    .references("snapshot", onDelete: .cascade)
                t.column("category", .text).notNull()
                t.column("totalBytes", .integer).notNull()
            }

            // Index for faster lookups by snapshotId
            try db.create(index: "idx_categorySnapshot_snapshotId", on: "categorySnapshot", columns: ["snapshotId"])
        }

        // Migration v12: Reset categorySnapshot rows if legacy category names are present
        migrator.registerMigration("v12_reset_legacy_category_snapshot_names") { db in
            let validCategories = GrowthCategory.allCases.map(\.rawValue)
            let placeholders = validCategories.map { _ in "?" }.joined(separator: ", ")

            let invalidCount = try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*)
                    FROM categorySnapshot
                    WHERE category NOT IN (\(placeholders))
                    """,
                arguments: StatementArguments(validCategories)
            ) ?? 0

            if invalidCount > 0 {
                try db.execute(sql: "DELETE FROM categorySnapshot")
            }
        }

        // Migration v13: Cleanup any invalid categorySnapshot rows (post-refactor safety)
        migrator.registerMigration("v13_cleanup_invalid_category_snapshot_rows") { db in
            let validCategories = GrowthCategory.allCases.map(\.rawValue)
            let placeholders = validCategories.map { _ in "?" }.joined(separator: ", ")

            let invalidCount = try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*)
                    FROM categorySnapshot
                    WHERE category NOT IN (\(placeholders))
                    """,
                arguments: StatementArguments(validCategories)
            ) ?? 0

            if invalidCount > 0 {
                try db.execute(sql: "DELETE FROM categorySnapshot")
            }
        }

        // Migration v14: Add subcategorySnapshot table for drill-down summaries
        migrator.registerMigration("v14_add_subcategory_snapshot") { db in
            try db.create(table: "subcategorySnapshot", ifNotExists: true) { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("snapshotId", .integer)
                    .notNull()
                    .references("snapshot", onDelete: .cascade)
                t.column("category", .text).notNull()
                t.column("subcategory", .text).notNull().defaults(to: "")
                t.column("totalBytes", .integer).notNull()
                t.column("fileCount", .integer).notNull()
                t.column("topItemsJSON", .text).notNull()
            }

            try db.create(
                index: "idx_subcategorySnapshot_snapshotId_category",
                on: "subcategorySnapshot",
                columns: ["snapshotId", "category"]
            )
        }

        // Migration v15: Add standalone pathId index for orphan cleanup and path lookups
        migrator.registerMigration("v15_add_snapshot_entry_pathid_index") { db in
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_snapshotEntry_pathId
                ON snapshotEntry(pathId)
                """)
        }

        // Migration v16: Add working set and recent growth journal tables
        migrator.registerMigration("v16_add_working_set_and_growth_journal") { db in
            try db.create(table: "workingSetEntry", ifNotExists: true) { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("trackedPathId", .text).notNull()
                t.column("pathId", .integer)
                    .notNull()
                    .references("paths", onDelete: .cascade)
                t.column("sizeBytes", .integer).notNull()
                t.column("updatedAt", .datetime).notNull()
            }

            try db.execute(sql: """
                CREATE UNIQUE INDEX IF NOT EXISTS idx_workingSetEntry_trackedPath_path
                ON workingSetEntry(trackedPathId, pathId)
                """)
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_workingSetEntry_trackedPath
                ON workingSetEntry(trackedPathId)
                """)
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_workingSetEntry_pathId
                ON workingSetEntry(pathId)
                """)

            try db.create(table: "growthJournalBucket", ifNotExists: true) { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("trackedPathId", .text).notNull()
                t.column("bucketStart", .datetime).notNull()
                t.column("category", .text).notNull()
                t.column("subcategory", .text).notNull().defaults(to: "")
                t.column("deltaBytes", .integer).notNull()
            }

            try db.execute(sql: """
                CREATE UNIQUE INDEX IF NOT EXISTS idx_growthJournalBucket_identity
                ON growthJournalBucket(trackedPathId, bucketStart, category, subcategory)
                """)
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_growthJournalBucket_trackedPath_time
                ON growthJournalBucket(trackedPathId, bucketStart)
                """)
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_growthJournalBucket_trackedPath_category_time
                ON growthJournalBucket(trackedPathId, category, bucketStart)
                """)
        }

        // Migration v17: Add persistent path classification for SQL-side category filtering
        migrator.registerMigration("v17_add_path_classification") { db in
            try db.create(table: "pathClassification", ifNotExists: true) { t in
                t.column("pathId", .integer)
                    .notNull()
                    .primaryKey()
                    .references("paths", onDelete: .cascade)
                t.column("category", .text).notNull()
                t.column("subcategory", .text).notNull().defaults(to: "")
            }

            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_pathClassification_category_subcategory_pathId
                ON pathClassification(category, subcategory, pathId)
                """)

            let upsert = try db.makeStatement(sql: """
                INSERT INTO pathClassification (pathId, category, subcategory)
                VALUES (?, ?, ?)
                ON CONFLICT(pathId) DO UPDATE SET
                    category = excluded.category,
                    subcategory = excluded.subcategory
                """)

            let rows = try Row.fetchAll(db, sql: "SELECT id, path FROM paths")
            for row in rows {
                guard
                    let pathId: Int64 = row["id"],
                    let path: String = row["path"]
                else {
                    continue
                }
                let category = GrowthCategory.categorize(path: path)
                let subcategory = GrowthCategory.subcategorize(path: path)?.rawValue ?? ""
                try upsert.execute(arguments: [pathId, category.rawValue, subcategory])
            }
        }

        // Migration v18: Add working-set category totals for live inventory reads
        migrator.registerMigration("v18_add_working_set_category_totals") { db in
            try db.create(table: "workingSetCategoryTotal", ifNotExists: true) { t in
                t.column("trackedPathId", .text).notNull()
                t.column("category", .text).notNull()
                t.column("totalBytes", .integer).notNull()
                t.column("updatedAt", .datetime).notNull()
                t.primaryKey(["trackedPathId", "category"])
            }

            try db.execute(sql: """
                INSERT INTO workingSetCategoryTotal (trackedPathId, category, totalBytes, updatedAt)
                SELECT
                    wse.trackedPathId,
                    pc.category,
                    COALESCE(SUM(wse.sizeBytes), 0) AS totalBytes,
                    MAX(wse.updatedAt) AS updatedAt
                FROM workingSetEntry wse
                JOIN pathClassification pc ON pc.pathId = wse.pathId
                GROUP BY wse.trackedPathId, pc.category
                HAVING totalBytes > 0
                ON CONFLICT(trackedPathId, category) DO UPDATE SET
                    totalBytes = excluded.totalBytes,
                    updatedAt = excluded.updatedAt
                """)
        }

        migrator.registerMigration("v19_add_working_set_refresh_staging") { db in
            try db.create(table: "workingSetRefreshStaging", ifNotExists: true) { t in
                t.column("sessionId", .text).notNull()
                t.column("path", .text).notNull()
                t.column("sizeBytes", .integer).notNull()
                t.column("category", .text).notNull()
                t.column("subcategory", .text).notNull().defaults(to: "")
                t.primaryKey(["sessionId", "path"])
            }

            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_workingSetRefreshStaging_sessionId
                ON workingSetRefreshStaging(sessionId)
                """)
        }

        // Migration v20: Make scan publication explicit so killed scans cannot
        // be mistaken for valid first-run baselines.
        migrator.registerMigration("v20_add_snapshot_lifecycle") { db in
            try db.alter(table: "snapshot") { t in
                t.add(column: "lifecycle", .text)
                    .notNull()
                    .defaults(to: Snapshot.Lifecycle.complete.rawValue)
            }
        }

        // Migration v21: Tag journal buckets by writer. Watcher buckets keep the
        // time a change happened; a full scan only adds the residual the watcher
        // missed, tagged 'scan' with the window it covers (`observedSince`).
        migrator.registerMigration("v21_journal_source") { db in
            try db.alter(table: "growthJournalBucket") { t in
                t.add(column: "source", .text)
                    .notNull()
                    .defaults(to: GrowthJournalBucket.Source.watch.rawValue)
                t.add(column: "observedSince", .datetime)
            }
            try db.execute(sql: "DROP INDEX IF EXISTS idx_growthJournalBucket_identity")
            try db.execute(sql: """
                CREATE UNIQUE INDEX idx_growthJournalBucket_identity
                ON growthJournalBucket(trackedPathId, bucketStart, category, subcategory, source)
                """)
        }

        // Migration v22: Record which place (unit) each change belongs to.
        // Existing rows keep `unitKey = ''` and are shown at category level
        // until they age out; no backfill, so the migration needs no SQL function.
        migrator.registerMigration("v22_journal_unit") { db in
            try db.alter(table: "growthJournalBucket") { t in
                t.add(column: "unitKey", .text).notNull().defaults(to: "")
            }
            try db.execute(sql: "DROP INDEX IF EXISTS idx_growthJournalBucket_identity")
            try db.execute(sql: """
                CREATE UNIQUE INDEX idx_growthJournalBucket_identity
                ON growthJournalBucket(trackedPathId, bucketStart, category, subcategory, source, unitKey)
                """)
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_growthJournalBucket_trackedPath_unit_time
                ON growthJournalBucket(trackedPathId, unitKey, bucketStart)
                """)
        }

        registerDrilldownIndexMigration(in: &migrator)
        registerOwnerUnitsMigration(in: &migrator)
        registerOwnerGroupsMigration(in: &migrator)
        registerJournalDetailMigration(in: &migrator)
        registerJournalCheckpointMigration(in: &migrator)
        registerDropPrefixIndexesMigration(in: &migrator)
        registerSnapshotEntryCountMigration(in: &migrator)
        registerSlimWorkingSetEntryMigration(in: &migrator)
        registerPathDirsMigration(in: &migrator)
        registerClassificationCodesMigration(in: &migrator)
        registerDeveloperToolCachesMigration(in: &migrator)

        return migrator
    }
}

// MARK: - Snapshot CRUD

extension DatabaseManager {
    struct JournalDeltaKey: Hashable, Sendable {
        let category: GrowthCategory
        let subcategory: GrowthSubcategory?
        /// `UnitResolver` key of the place the change belongs to.
        let unitKey: String
    }

    /// Creates a new snapshot with the current timestamp for a specific path
    /// - Parameters:
    ///   - trackedPathId: The ID of the TrackedPath this snapshot belongs to
    ///   - freeBytes: Optional volume free space at snapshot creation time
    /// - Returns: The inserted Snapshot with populated id
    func createSnapshot(
        trackedPathId: UUID,
        freeBytes: Int64? = nil,
        lifecycle: Snapshot.Lifecycle = .complete
    ) async throws -> Snapshot {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.write { db in
            var snapshot = Snapshot(
                trackedPathId: trackedPathId,
                createdAt: Date(),
                freeBytes: freeBytes,
                lifecycle: lifecycle
            )
            try snapshot.insert(db)
            // Snapshot created — id, trackedPathId, freeBytes logged via OSLog in callers
            return snapshot
        }
    }

    /// Publishes a staged snapshot after all scan payloads and summaries exist.
    func markSnapshotComplete(id: Int64, entryCount: Int) async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        try await dbPool.write { db in
            try db.execute(
                sql: "UPDATE snapshot SET lifecycle = ?, entryCount = ? WHERE id = ?",
                arguments: [Snapshot.Lifecycle.complete.rawValue, entryCount, id]
            )
            guard db.changesCount == 1 else {
                throw DatabaseError.snapshotVanished(id)
            }
        }
    }

    /// Creates a new snapshot by copying the current working set (pure in-DB copy, no filesystem I/O).
    /// Deletes all older snapshots for this path so the new one becomes the sole baseline.
    /// - Parameters:
    ///   - trackedPathId: The tracked path UUID
    ///   - freeBytes: Optional volume free space at creation time
    /// - Returns: The ID of the newly created snapshot
    func createSnapshotFromWorkingSet(trackedPathId: UUID, freeBytes: Int64?) async throws -> Int64 {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.write { db in
            // Create new snapshot row
            var snapshot = Snapshot(trackedPathId: trackedPathId, createdAt: Date(), freeBytes: freeBytes)
            try snapshot.insert(db)
            guard let newSnapshotId = snapshot.id else {
                throw DatabaseError.notInitialized
            }

            // Copy working set → snapshot entries (pure in-DB copy)
            try db.execute(
                sql: """
                    INSERT INTO snapshotEntry (snapshotId, pathId, sizeBytes)
                    SELECT ?, pathId, sizeBytes FROM workingSetEntry WHERE trackedPathKey = \(Self.workingSetKeySQL)
                    """,
                arguments: [newSnapshotId, trackedPathId.uuidString]
            )

            // Delete all older snapshots (FK CASCADE cleans snapshotEntry, categorySnapshot)
            try db.execute(
                sql: "DELETE FROM snapshot WHERE trackedPathId = ? AND id != ?",
                arguments: [trackedPathId.uuidString, newSnapshotId]
            )

            return newSnapshotId
        }
    }

    /// Deletes all growth journal buckets for a tracked path.
    func deleteGrowthJournalBuckets(trackedPathId: UUID) async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        try await dbPool.write { db in
            try Self.deleteJournalCheckpoints(trackedPathId: trackedPathId.uuidString, db: db)
            try db.execute(
                sql: "DELETE FROM growthJournalBucket WHERE trackedPathId = ?",
                arguments: [trackedPathId.uuidString]
            )
            try Self.deleteJournalDetail(trackedPathId: trackedPathId.uuidString, db: db)
        }
    }

    func deleteAllGrowthJournalBuckets() async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        try await dbPool.write { db in
            try db.execute(sql: "DELETE FROM growthJournalBucket")
            try Self.deleteJournalDetail(trackedPathId: nil, db: db)
            try Self.deleteJournalCheckpoints(db: db)
        }
    }

    /// Adds a single entry to a snapshot (for testing/debugging)
    /// - Parameters:
    ///   - snapshotId: The snapshot ID to add the entry to
    ///   - path: The file path
    ///   - sizeBytes: The size in bytes
    func addEntry(to snapshotId: Int64, path: String, sizeBytes: Int64) async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        try await dbPool.write { db in
            let pathId = try getOrCreatePathId(path: path, db: db)
            var entry = SnapshotEntry(snapshotId: snapshotId, pathId: pathId, sizeBytes: sizeBytes)
            try entry.insert(db)
        }
    }

    /// Adds multiple entries to a snapshot using multi-row batch inserts
    /// - Parameters:
    ///   - snapshotId: The snapshot ID to add entries to
    ///   - entries: Array of ScanResult values to insert
    ///
    /// Uses multi-row VALUES inserts in chunks of 500 rows (much fewer SQL round-trips
    /// than per-row prepared statement execution).
    func addEntries(
        to snapshotId: Int64,
        entries: [ScanResult],
        cancellationToken: ScanCancellationToken? = nil
    ) async throws {
        try await addEntriesCore(
            to: snapshotId,
            entries: entries,
            trackedPathId: nil,
            updatedAt: nil,
            cancellationToken: cancellationToken
        )
    }

    /// Internal implementation that optionally also writes to workingSetEntry in the same per-chunk transaction.
    /// When trackedPathId + updatedAt are provided the caller must restore or rebuild the working set on failure.
    func addEntriesWithWorkingSet(
        to snapshotId: Int64,
        entries: [ScanResult],
        trackedPathId: UUID,
        updatedAt: Date,
        cancellationToken: ScanCancellationToken? = nil
    ) async throws {
        try await addEntriesCore(
            to: snapshotId,
            entries: entries,
            trackedPathId: trackedPathId,
            updatedAt: updatedAt,
            cancellationToken: cancellationToken
        )
    }

    private func addEntriesCore(
        to snapshotId: Int64,
        entries: [ScanResult],
        trackedPathId: UUID?,
        updatedAt: Date?,
        cancellationToken: ScanCancellationToken?
    ) async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let sqlChunkSize = 500

        let trackedPathIdString = trackedPathId?.uuidString

        // Write each SQL chunk in its own transaction so cancellation can be observed
        // between chunks instead of waiting for a very large writer transaction to finish.
        for startIndex in stride(from: 0, to: entries.count, by: sqlChunkSize) {
            if Task.isCancelled || cancellationToken?.isCancelled == true {
                throw CancellationError()
            }

            let endIndex = min(startIndex + sqlChunkSize, entries.count)
            let batch = entries[startIndex..<endIndex]

            try await dbPool.write { db in
                let normalizedBatch = batch.map {
                    (
                        path: Self.normalizePath($0.path),
                        sizeBytes: $0.sizeBytes,
                        category: $0.category,
                        subcategory: $0.subcategory
                    )
                }
                let uniquePaths = Array(Set(normalizedBatch.map(\.path)))
                // Duplicate paths in one batch are expected (same path seen twice);
                // keep the latest classification instead of trapping via uniqueKeysWithValues.
                let classificationsByPath = Dictionary(
                    normalizedBatch.map {
                        ($0.path, ResolvedPathClassification(category: $0.category, subcategory: $0.subcategory))
                    },
                    uniquingKeysWith: { _, latest in latest }
                )
                let pathIdByPath = try fetchPathIds(
                    for: uniquePaths,
                    classificationsByPath: classificationsByPath,
                    db: db
                )

                // Build (snapshotId, pathId, sizeBytes) tuples for multi-row INSERT
                var snapshotRows: [(pathId: Int64, sizeBytes: Int64)] = []
                snapshotRows.reserveCapacity(normalizedBatch.count)
                for scanResult in normalizedBatch {
                    guard let pathId = pathIdByPath[scanResult.path] else {
                        throw DatabaseError.pathLookupFailed(scanResult.path)
                    }
                    snapshotRows.append((pathId: pathId, sizeBytes: scanResult.sizeBytes))
                }

                // Multi-row INSERT into snapshotEntry
                let valuePlaceholders = Array(repeating: "(?,?,?)", count: snapshotRows.count).joined(separator: ",")
                let insertSQL = "INSERT INTO snapshotEntry (snapshotId, pathId, sizeBytes) VALUES \(valuePlaceholders)"
                var args: [DatabaseValueConvertible?] = []
                args.reserveCapacity(snapshotRows.count * 3)
                for row in snapshotRows {
                    args.append(snapshotId)
                    args.append(row.pathId)
                    args.append(row.sizeBytes)
                }
                try db.execute(sql: insertSQL, arguments: StatementArguments(args))

                // Optionally also write to workingSetEntry in the same transaction
                if let trackedPathIdString, let updatedAt {
                    let workingSetKey = try Self.workingSetKey(trackedPathId: trackedPathIdString, db: db)
                    let wsPlaceholders = Array(repeating: "(?,?,?)", count: snapshotRows.count).joined(separator: ",")
                    let wsSQL = """
                        INSERT INTO workingSetEntry (trackedPathKey, pathId, sizeBytes)
                        VALUES \(wsPlaceholders)
                        ON CONFLICT(trackedPathKey, pathId) DO UPDATE SET
                            sizeBytes = excluded.sizeBytes
                        """
                    var wsArgs: [DatabaseValueConvertible?] = []
                    wsArgs.reserveCapacity(snapshotRows.count * 3)
                    for row in snapshotRows {
                        wsArgs.append(workingSetKey)
                        wsArgs.append(row.pathId)
                        wsArgs.append(row.sizeBytes)
                    }
                    try db.execute(sql: wsSQL, arguments: StatementArguments(wsArgs))
                    try Self.touchWorkingSet(key: workingSetKey, updatedAt: updatedAt, db: db)
                }
            }

            if Task.isCancelled || cancellationToken?.isCancelled == true {
                throw CancellationError()
            }
        }
    }

    /// Fetches all snapshots ordered by insertion (newest first)
    /// - Parameter trackedPathId: Optional filter to only fetch snapshots for a specific path
    /// - Returns: Array of snapshots
    func fetchAllSnapshots(trackedPathId: UUID? = nil) async throws -> [Snapshot] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.read { db in
            var request = Snapshot.all()
                .order(Snapshot.Columns.id.desc)
                .filter(Snapshot.Columns.lifecycle == Snapshot.Lifecycle.complete.rawValue)

            // Filter by trackedPathId if provided
            // Also exclude snapshots with empty trackedPathId (old snapshots before migration)
            if let trackedPathId = trackedPathId {
                let pathIdString = trackedPathId.uuidString
                request = request.filter(Snapshot.Columns.trackedPathId == pathIdString)
            } else {
                // When not filtering by path, still exclude empty trackedPathId entries
                request = request.filter(Snapshot.Columns.trackedPathId != "")
            }

            return try request.fetchAll(db)
        }
    }

    /// Fetches the most recent snapshots ordered by insertion (newest first).
    /// - Parameters:
    ///   - trackedPathId: Optional filter to only fetch snapshots for a specific path
    ///   - limit: Maximum number of snapshots to return
    /// - Returns: Array of recent snapshots
    func fetchRecentSnapshots(trackedPathId: UUID? = nil, limit: Int) async throws -> [Snapshot] {
        guard limit > 0 else { return [] }
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.read { db in
            var request = Snapshot.all()
                .order(Snapshot.Columns.id.desc)
                .limit(limit)
                .filter(Snapshot.Columns.lifecycle == Snapshot.Lifecycle.complete.rawValue)

            if let trackedPathId = trackedPathId {
                request = request.filter(Snapshot.Columns.trackedPathId == trackedPathId.uuidString)
            } else {
                request = request.filter(Snapshot.Columns.trackedPathId != "")
            }

            return try request.fetchAll(db)
        }
    }

    /// Fetches the creation date for a single snapshot id.
    func fetchSnapshotCreatedAt(snapshotId: Int64) async throws -> Date? {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.read { db in
            try Snapshot.filter(Snapshot.Columns.id == snapshotId).fetchOne(db)?.createdAt
        }
    }

    /// Fetches all entries for a specific snapshot ordered by path
    /// - Parameter snapshotId: The snapshot ID to fetch entries for
    /// - Returns: Array of SnapshotEntry values ordered by path ASC
    func fetchEntries(for snapshotId: Int64) async throws -> [SnapshotEntryWithPath] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.read { db in
            try SnapshotEntryWithPath.fetchAll(db, sql: """
                SELECT se.id, se.snapshotId, p.path AS path, se.sizeBytes
                FROM snapshotEntry se
                JOIN pathText p ON p.id = se.pathId
                WHERE se.snapshotId = ?
                ORDER BY p.path ASC
                """, arguments: [snapshotId])
        }
    }

    func fetchEntries(
        for snapshotId: Int64,
        atOrBelow rootPath: String,
        afterPath: String?,
        limit: Int
    ) async throws -> [(path: String, sizeBytes: Int64)] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let normalizedRoot = Self.normalizePath(rootPath)
        let rootPrefix = normalizedRoot == "/" ? "/" : normalizedRoot + "/"
        let rootPrefixUpperBound = Self.pathPrefixUpperBound(rootPrefix)
        let root = Self.splitPath(normalizedRoot)
        let keyset = Self.keysetLowerDir(rootPrefix: rootPrefix, afterPath: afterPath)

        return try await dbPool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT d.path || p.name AS path, se.sizeBytes AS sizeBytes, d.path AS dir, p.name AS name
                    FROM dirs d
                    CROSS JOIN paths p ON p.dirId = d.id AND p.name = ?
                    CROSS JOIN snapshotEntry se INDEXED BY idx_snapshotEntry_snapshotId_pathId
                        ON se.pathId = p.id AND se.snapshotId = ?
                    WHERE d.path = ? AND ?
                    UNION ALL
                    SELECT d.path || p.name, se.sizeBytes, d.path, p.name
                    FROM dirs d
                    CROSS JOIN paths p ON p.dirId = d.id
                    CROSS JOIN snapshotEntry se INDEXED BY idx_snapshotEntry_snapshotId_pathId
                        ON se.pathId = p.id AND se.snapshotId = ?
                    WHERE d.path >= ? AND d.path < ?
                      AND (d.path > ? OR p.name > ?)
                    ORDER BY dir, name
                    LIMIT ?
                    """,
                arguments: [
                    root.name, snapshotId, root.dir, afterPath == nil && normalizedRoot != "/",
                    snapshotId, keyset.lowerDir, rootPrefixUpperBound, keyset.afterDir, keyset.afterName,
                    limit
                ]
            ).map { (path: $0["path"] as String? ?? "", sizeBytes: $0["sizeBytes"] as Int64? ?? 0) }
        }
    }

    func hasSnapshotEntries(snapshotId: Int64, below folder: String) async throws -> Bool {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let prefix = Self.normalizePath(folder) + "/"
        return try await dbPool.read { db in
            try Bool.fetchOne(
                db,
                sql: """
                    SELECT EXISTS (
                        SELECT 1
                        FROM dirs d
                        CROSS JOIN paths p ON p.dirId = d.id
                        CROSS JOIN snapshotEntry se INDEXED BY idx_snapshotEntry_snapshotId_pathId
                            ON se.pathId = p.id AND se.snapshotId = ?
                        WHERE d.path >= ? AND d.path < ?
                    )
                    """,
                arguments: [snapshotId, prefix, Self.pathPrefixUpperBound(prefix)]
            ) ?? false
        }
    }

    /// Deletes a snapshot and all its entries (cascade handled by schema)
    /// - Parameter id: The snapshot ID to delete
    func deleteSnapshot(id: Int64) async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        try await dbPool.write { db in
            _ = try Snapshot.filter(id: id).deleteAll(db)
        }
    }

    /// Returns the number of entries for a given snapshot
    /// - Parameter snapshotId: The snapshot ID
    /// - Returns: Entry count
    func fetchEntryCount(for snapshotId: Int64) async throws -> Int {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM snapshotEntry WHERE snapshotId = ?", arguments: [snapshotId]) ?? 0
        }
    }

    func fetchComparableEntryCount(for snapshotId: Int64) async throws -> Int {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.read { db in
            try Int.fetchOne(
                db,
                sql: """
                    SELECT COALESCE(
                        (SELECT entryCount FROM snapshot WHERE id = ?),
                        (SELECT COUNT(*) FROM snapshotEntry WHERE snapshotId = ?)
                    )
                    """,
                arguments: [snapshotId, snapshotId]
            ) ?? 0
        }
    }

    /// Fetches the top N largest entries for a snapshot, ordered by size descending.
    /// This is much faster than fetchEntries for large snapshots when you only need big files.
    /// - Parameters:
    ///   - snapshotId: The snapshot ID
    ///   - limit: Maximum number of entries to return (default 500)
    /// - Returns: Array of SnapshotEntryWithPath ordered by sizeBytes DESC
    func fetchTopEntries(for snapshotId: Int64, limit: Int = 500) async throws -> [SnapshotEntryWithPath] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.read { db in
            try SnapshotEntryWithPath.fetchAll(db, sql: """
                SELECT se.id, se.snapshotId, p.path AS path, se.sizeBytes
                FROM snapshotEntry se
                JOIN pathText p ON p.id = se.pathId
                WHERE se.snapshotId = ?
                ORDER BY se.sizeBytes DESC, p.path ASC
                LIMIT ?
                """, arguments: [snapshotId, limit])
        }
    }

    /// Fetches entries for a snapshot with pagination, ordered by size descending.
    /// - Parameters:
    ///   - snapshotId: The snapshot ID
    ///   - offset: Number of entries to skip
    ///   - limit: Maximum number of entries to return
    /// - Returns: Array of SnapshotEntryWithPath ordered by sizeBytes DESC
    func fetchEntriesPaginated(for snapshotId: Int64, offset: Int, limit: Int) async throws -> [SnapshotEntryWithPath] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.read { db in
            try SnapshotEntryWithPath.fetchAll(db, sql: """
                SELECT se.id, se.snapshotId, p.path AS path, se.sizeBytes
                FROM snapshotEntry se
                JOIN pathText p ON p.id = se.pathId
                WHERE se.snapshotId = ?
                ORDER BY se.sizeBytes DESC, p.path ASC
                LIMIT ? OFFSET ?
                """, arguments: [snapshotId, limit, offset])
        }
    }

    /// Fetches entries for a snapshot with pagination, without ordering.
    /// Use when you need to scan the entire snapshot without paying sort costs.
    /// - Parameters:
    ///   - snapshotId: The snapshot ID
    ///   - offset: Number of entries to skip
    ///   - limit: Maximum number of entries to return
    /// - Returns: Array of SnapshotEntryWithPath in database order
    func fetchEntriesPaginatedUnordered(for snapshotId: Int64, offset: Int, limit: Int) async throws -> [SnapshotEntryWithPath] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.read { db in
            try SnapshotEntryWithPath.fetchAll(db, sql: """
                SELECT se.id, se.snapshotId, p.path AS path, se.sizeBytes
                FROM snapshotEntry se
                JOIN pathText p ON p.id = se.pathId
                WHERE se.snapshotId = ?
                LIMIT ? OFFSET ?
                """, arguments: [snapshotId, limit, offset])
        }
    }

    /// Fetches entries for a snapshot in primary-key order using cursor pagination.
    /// Avoids large OFFSET scans when walking very large snapshots end-to-end.
    func fetchEntriesPaginatedUnordered(
        for snapshotId: Int64,
        afterEntryId: Int64?,
        limit: Int
    ) async throws -> [SnapshotEntryWithPath] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.read { db in
            if let afterEntryId {
                return try SnapshotEntryWithPath.fetchAll(db, sql: """
                    SELECT se.id, se.snapshotId, p.path AS path, se.sizeBytes
                    FROM snapshotEntry se
                    JOIN pathText p ON p.id = se.pathId
                    WHERE se.snapshotId = ? AND se.id > ?
                    ORDER BY se.id
                    LIMIT ?
                    """, arguments: [snapshotId, afterEntryId, limit])
            }

            return try SnapshotEntryWithPath.fetchAll(db, sql: """
                SELECT se.id, se.snapshotId, p.path AS path, se.sizeBytes
                FROM snapshotEntry se
                JOIN pathText p ON p.id = se.pathId
                WHERE se.snapshotId = ?
                ORDER BY se.id
                LIMIT ?
                """, arguments: [snapshotId, limit])
        }
    }

    /// Returns the total bytes stored in a snapshot without materializing every row.
    func sumEntrySizes(for snapshotId: Int64) async throws -> Int64 {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.read { db in
            try Int64.fetchOne(
                db,
                sql: "SELECT COALESCE(SUM(sizeBytes), 0) FROM snapshotEntry WHERE snapshotId = ?",
                arguments: [snapshotId]
            ) ?? 0
        }
    }

    static let incrementalAutoVacuumMode = 2

    func autoVacuumMode() async throws -> Int {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.read { db in
            try Int.fetchOne(db, sql: "PRAGMA auto_vacuum") ?? 0
        }
    }

    func vacuumIntoIncrementalAutoVacuum() async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        try await dbPool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL")
            try db.execute(sql: "VACUUM")
        }
    }

    func incrementalVacuum(pages: Int) async throws -> Int64 {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let pageLimit = max(1, pages)
        return try await dbPool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA incremental_vacuum(\(pageLimit))")
            return try Int64.fetchOne(db, sql: "PRAGMA freelist_count") ?? 0
        }
    }

    /// Truncates the SQLite WAL file to reclaim space.
    /// - Returns: false when a reader kept the checkpoint from finishing (SQLite reports busy without throwing).
    @discardableResult
    func checkpointWalTruncate() async throws -> Bool {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.writeWithoutTransaction { db in
            let busy = try Int.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)") ?? 1
            return busy == 0
        }
    }

    func optimizeQueryPlanner() async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        try await dbPool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA analysis_limit = 400")
            // System SQLite before 3.46 ignores the 0x10000 "check all tables" bit and
            // only analyzes tables this connection queried, so it would never seed stats.
            let hasStatistics = try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'sqlite_stat1')
                """) ?? false
            if !hasStatistics {
                try db.execute(sql: "ANALYZE")
            }
            try db.execute(sql: "PRAGMA optimize = 0x10002")
        }
    }

    // MARK: - Category Snapshot

    /// Writes a category total to the categorySnapshot table
    /// - Parameters:
    ///   - snapshotId: The snapshot ID to associate with
    ///   - category: The category name
    ///   - totalBytes: The total bytes for this category
    func writeCategorySnapshot(snapshotId: Int64, category: String, totalBytes: Int64) throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        try dbPool.write { db in
            try db.execute(
                sql: "INSERT INTO categorySnapshot (snapshotId, category, totalBytes) VALUES (?, ?, ?)",
                arguments: [snapshotId, category, totalBytes]
            )
        }
    }

    /// Replaces all category totals for a snapshot in a single transaction.
    func replaceCategorySnapshots(snapshotId: Int64, totals: [GrowthCategory: Int64]) async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        try await dbPool.write { db in
            try db.execute(sql: "DELETE FROM categorySnapshot WHERE snapshotId = ?", arguments: [snapshotId])

            guard !totals.isEmpty else { return }

            let statement = try db.makeStatement(
                sql: "INSERT INTO categorySnapshot (snapshotId, category, totalBytes) VALUES (?, ?, ?)"
            )

            for category in GrowthCategory.allCases {
                guard let totalBytes = totals[category], totalBytes > 0 else { continue }
                try statement.execute(arguments: [snapshotId, category.rawValue, totalBytes])
            }
        }
    }

    /// Fetches current category totals for a snapshot.
    func fetchCategoryTotals(for snapshotId: Int64) async throws -> [CategoryInventoryItem] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT category, totalBytes
                    FROM categorySnapshot
                    WHERE snapshotId = ?
                    ORDER BY totalBytes DESC
                    """,
                arguments: [snapshotId]
            )

            return rows.compactMap { row in
                guard
                    let categoryRaw: String = row["category"],
                    let category = GrowthCategory(rawValue: categoryRaw)
                else {
                    return nil
                }

                let totalBytes: Int64 = row["totalBytes"] ?? 0
                return CategoryInventoryItem(
                    category: category,
                    currentSizeBytes: totalBytes,
                    recentGrowthStory: nil
                )
            }
        }
    }

    func fetchWorkingSetCategoryTotals(for trackedPathId: UUID) async throws -> [CategoryInventoryItem] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let trackedPathIdString = trackedPathId.uuidString

        return try await dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT category, totalBytes
                    FROM workingSetCategoryTotal
                    WHERE trackedPathId = ?
                    ORDER BY totalBytes DESC, category ASC
                    """,
                arguments: [trackedPathIdString]
            )

            return rows.compactMap { row in
                guard
                    let categoryRaw: String = row["category"],
                    let category = GrowthCategory(rawValue: categoryRaw)
                else {
                    return nil
                }

                let totalBytes: Int64 = row["totalBytes"] ?? 0
                guard totalBytes > 0 else { return nil }

                return CategoryInventoryItem(
                    category: category,
                    currentSizeBytes: totalBytes,
                    recentGrowthStory: nil
                )
            }
        }
    }

    /// Replaces the working set with a snapshot's entries and rebuilds every
    /// derived table in the same transaction. `drilldownIndex` is the index the
    /// scan that wrote the snapshot accumulated in memory; without it the index
    /// is recomputed from the new working set.
    func rebuildWorkingSet(
        from snapshotId: Int64,
        trackedPathId: UUID,
        updatedAt: Date = Date(),
        drilldownIndex: DrilldownIndexBuilder? = nil
    ) async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let trackedPathIdString = trackedPathId.uuidString

        try await dbPool.write { db in
            try Self.clearWorkingSetRows(trackedPathId: trackedPathIdString, db: db)

            let workingSetKey = try Self.workingSetKey(trackedPathId: trackedPathIdString, db: db)
            try db.execute(
                sql: """
                    INSERT INTO workingSetEntry (trackedPathKey, pathId, sizeBytes)
                    SELECT ?, pathId, sizeBytes
                    FROM snapshotEntry
                    WHERE snapshotId = ?
                    """,
                arguments: [workingSetKey, snapshotId]
            )
            if db.changesCount > 0 {
                try Self.touchWorkingSet(key: workingSetKey, updatedAt: updatedAt, db: db)
            }

            try db.execute(
                sql: "DELETE FROM workingSetCategoryTotal WHERE trackedPathId = ?",
                arguments: [trackedPathIdString]
            )

            try db.execute(
                sql: """
                    INSERT INTO workingSetCategoryTotal (trackedPathId, category, totalBytes, updatedAt)
                    SELECT
                        ?,
                        \(Self.classificationNameSQL("pc.category")),
                        COALESCE(SUM(se.sizeBytes), 0),
                        ?
                    FROM snapshotEntry se
                    JOIN pathClassification pc ON pc.pathId = se.pathId
                    WHERE se.snapshotId = ?
                    GROUP BY pc.category
                    HAVING COALESCE(SUM(se.sizeBytes), 0) > 0
                    """,
                arguments: [trackedPathIdString, updatedAt, snapshotId]
            )

            if let drilldownIndex {
                try Self.replaceDrilldownIndex(trackedPathId: trackedPathIdString, builder: drilldownIndex, db: db)
            } else {
                try Self.rebuildDrilldownIndex(trackedPathId: trackedPathIdString, db: db)
            }
        }
    }

    /// Clears working-set entries for a tracked path in preparation for an inline rebuild.
    ///
    /// Must be called before the first `addEntriesWithWorkingSet` batch so subsequent
    /// ON CONFLICT upserts don't accumulate stale rows from a previous scan.
    func clearWorkingSetEntries(trackedPathId: UUID) async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let trackedPathIdString = trackedPathId.uuidString
        try await dbPool.write { db in
            try Self.clearWorkingSetRows(trackedPathId: trackedPathIdString, db: db)
            try db.execute(
                sql: "DELETE FROM workingSetCategoryTotal WHERE trackedPathId = ?",
                arguments: [trackedPathIdString]
            )
            try Self.clearDrilldownIndex(trackedPathId: trackedPathIdString, db: db)
        }
    }

    /// Restores the live working set to the latest complete snapshot for a tracked path.
    /// If no complete snapshot exists, clears live rows for that path.
    /// Returns the snapshot ID used for restore, or nil when rows were cleared.
    @discardableResult
    func restoreWorkingSetFromLatestSnapshotOrClear(trackedPathId: UUID) async throws -> Int64? {
        let latestSnapshots = try await fetchRecentSnapshots(trackedPathId: trackedPathId, limit: 1)
        if let latestSnapshot = latestSnapshots.first, let latestSnapshotId = latestSnapshot.id {
            try await rebuildWorkingSet(
                from: latestSnapshotId,
                trackedPathId: trackedPathId,
                updatedAt: latestSnapshot.createdAt
            )
            return latestSnapshotId
        }

        try await clearWorkingSetEntries(trackedPathId: trackedPathId)
        return nil
    }

    /// Replaces all working-set category totals and the drilldown index for a
    /// tracked path using the scan's in-memory totals.
    ///
    /// Used by the inline working-set path (alsoWriteWorkingSet = true) to avoid a separate
    /// SQL GROUP BY over 2.2M rows after scan completion.
    func replaceWorkingSetCategoryTotals(
        trackedPathId: UUID,
        totals: [GrowthCategory: Int64],
        drilldownIndex: DrilldownIndexBuilder,
        updatedAt: Date
    ) async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let trackedPathIdString = trackedPathId.uuidString

        try await dbPool.write { db in
            try db.execute(
                sql: "DELETE FROM workingSetCategoryTotal WHERE trackedPathId = ?",
                arguments: [trackedPathIdString]
            )
            try Self.replaceDrilldownIndex(trackedPathId: trackedPathIdString, builder: drilldownIndex, db: db)

            guard !totals.isEmpty else { return }

            let nonZeroTotals = totals.filter { $0.value > 0 }
            guard !nonZeroTotals.isEmpty else { return }

            let valuePlaceholders = Array(repeating: "(?,?,?,?)", count: nonZeroTotals.count).joined(separator: ",")
            let sql = "INSERT INTO workingSetCategoryTotal (trackedPathId, category, totalBytes, updatedAt) VALUES \(valuePlaceholders)"
            var args: [DatabaseValueConvertible?] = []
            args.reserveCapacity(nonZeroTotals.count * 4)
            for (category, totalBytes) in nonZeroTotals {
                args.append(trackedPathIdString)
                args.append(category.rawValue)
                args.append(totalBytes)
                args.append(updatedAt)
            }
            try db.execute(sql: sql, arguments: StatementArguments(args))
        }
    }

    func replaceWorkingSetSubtree(
        trackedPathId: UUID,
        rootPath: String,
        entries: [ScanResult],
        updatedAt: Date = Date()
    ) async throws -> [JournalDeltaKey: Int64] {
        let stagingSessionId = UUID().uuidString
        try await clearWorkingSetRefreshStaging(sessionId: stagingSessionId)

        do {
            if !entries.isEmpty {
                try await appendWorkingSetRefreshStaging(
                    sessionId: stagingSessionId,
                    entries: entries
                )
            }

            return try await replaceWorkingSetSubtree(
                trackedPathId: trackedPathId,
                rootPath: rootPath,
                stagingSessionId: stagingSessionId,
                updatedAt: updatedAt
            )
        } catch {
            try? await clearWorkingSetRefreshStaging(sessionId: stagingSessionId)
            throw error
        }
    }

    func replaceWorkingSetFile(
        trackedPathId: UUID,
        entry: ScanResult,
        updatedAt: Date = Date()
    ) async throws -> [JournalDeltaKey: Int64] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let trackedPathIdString = trackedPathId.uuidString

        return try await dbPool.write { db in
            try Self.replaceWorkingSetFileRows(
                trackedPathId: trackedPathIdString,
                entry: entry,
                updatedAt: updatedAt,
                db: db
            )
        }
    }

    private static func replaceWorkingSetFileRows(
        trackedPathId trackedPathIdString: String,
        entry: ScanResult,
        updatedAt: Date,
        db: Database
    ) throws -> [JournalDeltaKey: Int64] {
        let normalizedPath = Self.normalizePath(entry.path)
        let newState = WorkingSetFileState(
            category: entry.category,
            subcategory: entry.subcategory,
            sizeBytes: entry.sizeBytes
        )

        guard let pathId = try Self.insertPath(normalizedPath, db: db) else {
            return [:]
        }

        let oldState = try Self.fetchWorkingSetFileState(trackedPathId: trackedPathIdString, pathId: pathId, db: db)

        try db.execute(
            sql: """
                INSERT INTO pathClassification (pathId, category, subcategory)
                VALUES (?, \(Self.classificationCodeSQL), \(Self.classificationCodeSQL))
                ON CONFLICT(pathId) DO UPDATE SET
                    category = excluded.category,
                    subcategory = excluded.subcategory
                """,
            arguments: [pathId, newState.category.rawValue, newState.subcategory?.rawValue ?? ""]
        )

        let workingSetKey = try Self.workingSetKey(trackedPathId: trackedPathIdString, db: db)
        try db.execute(
            sql: """
                INSERT INTO workingSetEntry (trackedPathKey, pathId, sizeBytes)
                VALUES (?, ?, ?)
                ON CONFLICT(trackedPathKey, pathId) DO UPDATE SET
                    sizeBytes = excluded.sizeBytes
                """,
            arguments: [workingSetKey, pathId, newState.sizeBytes]
        )
        try Self.touchWorkingSet(key: workingSetKey, updatedAt: updatedAt, db: db)

        return try Self.applyWorkingSetChanges(
            [WorkingSetFileChange(pathId: pathId, path: normalizedPath, old: oldState, new: newState)],
            trackedPathId: trackedPathIdString,
            updatedAt: updatedAt,
            db: db
        )
    }

    /// The working-set state of one file; nil when it is not in the working
    /// set or has no classification.
    private static func fetchWorkingSetFileState(
        trackedPathId: String,
        pathId: Int64,
        db: Database
    ) throws -> WorkingSetFileState? {
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT wse.sizeBytes AS sizeBytes, pc.category AS category, pc.subcategory AS subcategory
                FROM workingSetEntry wse
                JOIN pathClassification pc ON pc.pathId = wse.pathId
                WHERE wse.trackedPathKey = \(Self.workingSetKeySQL) AND wse.pathId = ?
                """,
            arguments: [trackedPathId, pathId]
        ) else {
            return nil
        }
        var names = try classificationNameCache.names(db)
        return try workingSetFileState(
            categoryCode: row["category"],
            subcategoryCode: row["subcategory"],
            sizeBytes: row["sizeBytes"],
            names: &names,
            db: db
        )
    }

    private static func workingSetFileState(
        categoryCode: Int64?,
        subcategoryCode: Int64?,
        sizeBytes: Int64?,
        names: inout ClassificationNames,
        db: Database
    ) throws -> WorkingSetFileState? {
        let cache = classificationNameCache
        return workingSetFileState(
            category: try cache.name(code: categoryCode, names: &names, db: db),
            subcategory: try cache.name(code: subcategoryCode, names: &names, db: db),
            sizeBytes: sizeBytes
        )
    }

    private static func workingSetFileState(
        category rawCategory: String?,
        subcategory rawSubcategory: String?,
        sizeBytes: Int64?
    ) -> WorkingSetFileState? {
        guard let rawCategory, let category = GrowthCategory(rawValue: rawCategory), let sizeBytes else {
            return nil
        }
        return WorkingSetFileState(
            category: category,
            subcategory: rawSubcategory.flatMap { GrowthSubcategory(rawValue: $0) },
            sizeBytes: sizeBytes
        )
    }

    func removeWorkingSetPathOrSubtree(
        trackedPathId: UUID,
        rootPath: String,
        updatedAt: Date = Date()
    ) async throws -> [JournalDeltaKey: Int64] {
        if let exactDeltas = try await removeWorkingSetFileIfPresent(
            trackedPathId: trackedPathId,
            path: rootPath,
            updatedAt: updatedAt
        ) {
            return exactDeltas
        }

        return try await replaceWorkingSetSubtree(
            trackedPathId: trackedPathId,
            rootPath: rootPath,
            entries: [],
            updatedAt: updatedAt
        )
    }

    private func removeWorkingSetFileIfPresent(
        trackedPathId: UUID,
        path: String,
        updatedAt: Date
    ) async throws -> [JournalDeltaKey: Int64]? {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let trackedPathIdString = trackedPathId.uuidString

        return try await dbPool.write { db in
            try Self.removeWorkingSetFileRowsIfPresent(
                trackedPathId: trackedPathIdString,
                path: path,
                updatedAt: updatedAt,
                db: db
            )
        }
    }

    private static func removeWorkingSetFileRowsIfPresent(
        trackedPathId trackedPathIdString: String,
        path: String,
        updatedAt: Date,
        db: Database
    ) throws -> [JournalDeltaKey: Int64]? {
        let normalizedPath = Self.normalizePath(path)

        guard let pathId = try Int64.fetchOne(
            db,
            sql: """
                SELECT wse.pathId
                FROM workingSetEntry wse
                WHERE wse.trackedPathKey = \(Self.workingSetKeySQL)
                  AND wse.pathId = (\(Self.pathIdSQL))
                """,
            arguments: [trackedPathIdString] + Self.pathIdArguments(normalizedPath)
        ) else {
            return nil
        }

        let oldState = try Self.fetchWorkingSetFileState(trackedPathId: trackedPathIdString, pathId: pathId, db: db)

        try db.execute(
            sql: "DELETE FROM workingSetEntry WHERE trackedPathKey = \(Self.workingSetKeySQL) AND pathId = ?",
            arguments: [trackedPathIdString, pathId]
        )

        return try Self.applyWorkingSetChanges(
            [WorkingSetFileChange(pathId: pathId, path: normalizedPath, old: oldState, new: nil)],
            trackedPathId: trackedPathIdString,
            updatedAt: updatedAt,
            db: db
        )
    }

    private static func removeWorkingSetSubtreeRows(
        trackedPathId trackedPathIdString: String,
        rootPath: String,
        updatedAt: Date,
        db: Database
    ) throws -> [JournalDeltaKey: Int64] {
        let subtreeArguments = Self.subtreeArguments(root: Self.normalizePath(rootPath))

        let oldRows = try Row.fetchAll(
            db,
            sql: """
                SELECT
                    s.id AS pathId,
                    s.path AS path,
                    wse.sizeBytes AS sizeBytes,
                    pc.category AS category,
                    pc.subcategory AS subcategory
                FROM (\(Self.subtreePathsSQL)) s
                CROSS JOIN workingSetEntry wse
                    ON wse.trackedPathKey = \(Self.workingSetKeySQL) AND wse.pathId = s.id
                JOIN pathClassification pc ON pc.pathId = wse.pathId
                """,
            arguments: subtreeArguments + [trackedPathIdString]
        )

        var names = try classificationNameCache.names(db)
        var changes: [WorkingSetFileChange] = []
        changes.reserveCapacity(oldRows.count)
        for row in oldRows {
            guard let pathId: Int64 = row["pathId"], let path: String = row["path"] else { continue }
            changes.append(WorkingSetFileChange(
                pathId: pathId,
                path: path,
                old: try Self.workingSetFileState(
                    categoryCode: row["category"],
                    subcategoryCode: row["subcategory"],
                    sizeBytes: row["sizeBytes"],
                    names: &names,
                    db: db
                ),
                new: nil
            ))
        }

        try db.execute(
            sql: """
                DELETE FROM workingSetEntry
                WHERE trackedPathKey = \(Self.workingSetKeySQL)
                  AND pathId IN (SELECT id FROM (\(Self.subtreePathsSQL)))
                """,
            arguments: [trackedPathIdString] + subtreeArguments
        )

        return try Self.applyWorkingSetChanges(
            changes,
            trackedPathId: trackedPathIdString,
            updatedAt: updatedAt,
            db: db
        )
    }

    func fetchWorkingSetSizes(trackedPathId: UUID, paths: [String]) async throws -> [String: Int64] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }
        guard !paths.isEmpty else { return [:] }

        let trackedPathIdString = trackedPathId.uuidString
        let normalizedPaths = paths.map { Self.normalizePath($0) }
        let chunkSize = 500

        return try await dbPool.read { db in
            var sizes: [String: Int64] = [:]
            for startIndex in stride(from: 0, to: normalizedPaths.count, by: chunkSize) {
                let chunk = Array(normalizedPaths[startIndex..<min(startIndex + chunkSize, normalizedPaths.count)])
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        \(Self.pathValuesSQL(count: chunk.count))
                        SELECT input.dir || input.name AS path, wse.sizeBytes AS sizeBytes
                        FROM input
                        CROSS JOIN dirs d ON d.path = input.dir
                        CROSS JOIN paths p ON p.dirId = d.id AND p.name = input.name
                        CROSS JOIN workingSetEntry wse
                            ON wse.trackedPathKey = \(Self.workingSetKeySQL) AND wse.pathId = p.id
                        """,
                    arguments: StatementArguments(Self.pathValueArguments(chunk) + [trackedPathIdString])
                )
                for row in rows {
                    if let path: String = row["path"], let sizeBytes: Int64 = row["sizeBytes"] {
                        sizes[path] = sizeBytes
                    }
                }
            }
            return sizes
        }
    }

    /// The outermost of `folders` the working set knows no file below: new,
    /// renamed or moved in.
    func foldersUnknownToWorkingSet(trackedPathId: UUID, folders: Set<String>) async throws -> Set<String> {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }
        guard !folders.isEmpty else { return [] }

        let trackedPathIdString = trackedPathId.uuidString
        let parentsFirst = folders.map(Self.normalizePath).sorted()

        return try await dbPool.read { db in
            guard let key = try Int64.fetchOne(db, sql: "SELECT \(Self.workingSetKeySQL)", arguments: [trackedPathIdString]) else {
                return []
            }
            let statement = try db.makeStatement(sql: """
                SELECT EXISTS (
                    SELECT 1
                    FROM dirs d
                    CROSS JOIN paths p ON p.dirId = d.id
                    CROSS JOIN workingSetEntry wse ON wse.trackedPathKey = ? AND wse.pathId = p.id
                    WHERE d.path >= ? AND d.path < ?
                )
                """)
            var unknown: Set<String> = []
            for folder in parentsFirst where !unknown.containsPathOrAncestor(of: folder) {
                let prefix = folder + "/"
                let isKnown = try Bool.fetchOne(statement, arguments: [key, prefix, Self.pathPrefixUpperBound(prefix)]) ?? true
                if !isKnown {
                    unknown.insert(folder)
                }
            }
            return unknown
        }
    }

    func fetchWorkingSetEntries(
        trackedPathId: UUID,
        atOrBelow rootPath: String,
        afterPath: String?,
        limit: Int
    ) async throws -> [ScanResult] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let trackedPathIdString = trackedPathId.uuidString
        let normalizedRoot = Self.normalizePath(rootPath)
        let rootPrefix = normalizedRoot == "/" ? "/" : normalizedRoot + "/"
        let rootPrefixUpperBound = Self.pathPrefixUpperBound(rootPrefix)
        let root = Self.splitPath(normalizedRoot)
        let keyset = Self.keysetLowerDir(rootPrefix: rootPrefix, afterPath: afterPath)

        return try await dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT d.path || p.name AS path, wse.sizeBytes AS sizeBytes, d.path AS dir, p.name AS name
                    FROM dirs d
                    CROSS JOIN paths p ON p.dirId = d.id AND p.name = ?
                    CROSS JOIN workingSetEntry wse
                        ON wse.trackedPathKey = \(Self.workingSetKeySQL) AND wse.pathId = p.id
                    WHERE d.path = ? AND ?
                    UNION ALL
                    SELECT d.path || p.name, wse.sizeBytes, d.path, p.name
                    FROM dirs d
                    CROSS JOIN paths p ON p.dirId = d.id
                    CROSS JOIN workingSetEntry wse
                        ON wse.trackedPathKey = \(Self.workingSetKeySQL) AND wse.pathId = p.id
                    WHERE d.path >= ? AND d.path < ?
                      AND (d.path > ? OR p.name > ?)
                    ORDER BY dir, name
                    LIMIT ?
                    """,
                arguments: [
                    root.name, trackedPathIdString, root.dir, afterPath == nil && normalizedRoot != "/",
                    trackedPathIdString, keyset.lowerDir, rootPrefixUpperBound, keyset.afterDir, keyset.afterName,
                    limit
                ]
            )
            return rows.compactMap { row in
                guard let path: String = row["path"], let sizeBytes: Int64 = row["sizeBytes"] else { return nil }
                return ScanResult(path: path, sizeBytes: sizeBytes)
            }
        }
    }

    enum WorkingSetPointChange: Sendable {
        case file(ScanResult)
        case removal(String)

        var rootPath: String {
            switch self {
            case .file(let result): result.path
            case .removal(let path): path
            }
        }
    }

    struct WorkingSetPointFailure: Sendable {
        let rootPath: String
        let message: String
    }

    struct WorkingSetPointBatchResult: Sendable {
        let deltas: [JournalDeltaKey: Int64]
        let failures: [WorkingSetPointFailure]
    }

    /// Applies file replacements and removals in one write transaction, each in
    /// its own savepoint so a failing change rolls back alone. The merged
    /// deltas plus `extraDeltas` are journalled in the same transaction.
    func applyWorkingSetPointChanges(
        trackedPathId: UUID,
        changes: [WorkingSetPointChange],
        extraDeltas: [JournalDeltaKey: Int64],
        journalBucketStart: Date,
        updatedAt: Date
    ) async throws -> WorkingSetPointBatchResult {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let trackedPathIdString = trackedPathId.uuidString

        return try await dbPool.write { db in
            var mergedDeltas = extraDeltas
            var failures: [WorkingSetPointFailure] = []

            for change in changes {
                do {
                    var deltas: [JournalDeltaKey: Int64] = [:]
                    try db.inSavepoint {
                        switch change {
                        case .file(let entry):
                            deltas = try Self.replaceWorkingSetFileRows(
                                trackedPathId: trackedPathIdString,
                                entry: entry,
                                updatedAt: updatedAt,
                                db: db
                            )
                        case .removal(let path):
                            if let exact = try Self.removeWorkingSetFileRowsIfPresent(
                                trackedPathId: trackedPathIdString,
                                path: path,
                                updatedAt: updatedAt,
                                db: db
                            ) {
                                deltas = exact
                            } else {
                                deltas = try Self.removeWorkingSetSubtreeRows(
                                    trackedPathId: trackedPathIdString,
                                    rootPath: path,
                                    updatedAt: updatedAt,
                                    db: db
                                )
                            }
                        }
                        return .commit
                    }
                    for (key, delta) in deltas where delta != 0 {
                        mergedDeltas[key, default: 0] += delta
                    }
                } catch {
                    failures.append(WorkingSetPointFailure(
                        rootPath: change.rootPath,
                        message: error.localizedDescription
                    ))
                }
            }

            mergedDeltas = mergedDeltas.filter { $0.value != 0 }
            try Self.upsertGrowthJournalBucketRows(
                trackedPathId: trackedPathIdString,
                deltasByBucketStart: [journalBucketStart: mergedDeltas],
                source: .watch,
                observedSince: nil,
                db: db
            )

            return WorkingSetPointBatchResult(deltas: mergedDeltas, failures: failures)
        }
    }

    func appendWorkingSetRefreshStaging(
        sessionId: String,
        entries: [ScanResult]
    ) async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        guard !entries.isEmpty else { return }

        let sqlChunkSize = 500

        try await dbPool.write { db in
            for startIndex in stride(from: 0, to: entries.count, by: sqlChunkSize) {
                let endIndex = min(startIndex + sqlChunkSize, entries.count)
                let batch = entries[startIndex..<endIndex]
                let normalizedBatch = batch.map {
                    (
                        parts: Self.splitPath(Self.normalizePath($0.path)),
                        sizeBytes: $0.sizeBytes,
                        category: $0.category.rawValue,
                        subcategory: $0.subcategory?.rawValue ?? ""
                    )
                }

                let placeholders = Array(repeating: "(?,?,?,?,?,?)", count: normalizedBatch.count).joined(separator: ",")
                let sql = """
                    INSERT INTO workingSetRefreshStaging (sessionId, dir, name, sizeBytes, category, subcategory)
                    VALUES \(placeholders)
                    ON CONFLICT(sessionId, dir, name) DO UPDATE SET
                        sizeBytes = excluded.sizeBytes,
                        category = excluded.category,
                        subcategory = excluded.subcategory
                    """

                var arguments: [DatabaseValueConvertible?] = []
                arguments.reserveCapacity(normalizedBatch.count * 6)
                for entry in normalizedBatch {
                    arguments.append(sessionId)
                    arguments.append(entry.parts.dir)
                    arguments.append(entry.parts.name)
                    arguments.append(entry.sizeBytes)
                    arguments.append(entry.category)
                    arguments.append(entry.subcategory)
                }

                try db.execute(sql: sql, arguments: StatementArguments(arguments))
            }
        }
    }

    func clearWorkingSetRefreshStaging(sessionId: String? = nil) async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        try await dbPool.write { db in
            try Self.clearWorkingSetRefreshStagingRows(sessionId: sessionId, db: db)
        }
    }

    private static func clearWorkingSetRefreshStagingRows(sessionId: String? = nil, db: Database) throws {
        if let sessionId {
            try db.execute(
                sql: "DELETE FROM workingSetRefreshStaging WHERE sessionId = ?",
                arguments: [sessionId]
            )
        } else {
            try db.execute(sql: "DELETE FROM workingSetRefreshStaging")
        }
    }

    func replaceWorkingSetSubtree(
        trackedPathId: UUID,
        rootPath: String,
        stagingSessionId: String,
        updatedAt: Date = Date()
    ) async throws -> [JournalDeltaKey: Int64] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let trackedPathIdString = trackedPathId.uuidString
        let subtreeArguments = Self.subtreeArguments(root: Self.normalizePath(rootPath))

        return try await dbPool.write { db in
            try db.execute(
                sql: """
                    INSERT OR IGNORE INTO dirs (path)
                    SELECT dir
                    FROM workingSetRefreshStaging
                    WHERE sessionId = ?
                    """,
                arguments: [stagingSessionId]
            )
            try db.execute(
                sql: """
                    INSERT OR IGNORE INTO paths (dirId, name)
                    SELECT d.id, s.name
                    FROM workingSetRefreshStaging s
                    CROSS JOIN dirs d ON d.path = s.dir
                    WHERE s.sessionId = ?
                    """,
                arguments: [stagingSessionId]
            )

            // Old states are read before the classification upsert below, so a
            // reclassified file leaves its previous group.
            let changeRows = try Row.fetchAll(
                db,
                sql: """
                    WITH oldRows AS (
                        SELECT
                            sub.id AS pathId,
                            sub.path AS path,
                            wse.sizeBytes AS sizeBytes,
                            \(Self.classificationNameSQL("pc.category")) AS category,
                            \(Self.classificationNameSQL("pc.subcategory")) AS subcategory
                        FROM (\(Self.subtreePathsSQL)) sub
                        CROSS JOIN workingSetEntry wse
                            ON wse.trackedPathKey = \(Self.workingSetKeySQL) AND wse.pathId = sub.id
                        JOIN pathClassification pc ON pc.pathId = wse.pathId
                    ),
                    newRows AS (
                        SELECT
                            p.id AS pathId,
                            d.path || p.name AS path,
                            MAX(s.sizeBytes) AS sizeBytes,
                            s.category AS category,
                            s.subcategory AS subcategory
                        FROM workingSetRefreshStaging s
                        CROSS JOIN dirs d ON d.path = s.dir
                        CROSS JOIN paths p ON p.dirId = d.id AND p.name = s.name
                        WHERE s.sessionId = ?
                        GROUP BY p.id
                    )
                    SELECT
                        o.pathId AS pathId, o.path AS path,
                        o.sizeBytes AS oldSize, o.category AS oldCategory, o.subcategory AS oldSubcategory,
                        n.sizeBytes AS newSize, n.category AS newCategory, n.subcategory AS newSubcategory
                    FROM oldRows o
                    LEFT JOIN newRows n ON n.pathId = o.pathId
                    WHERE n.pathId IS NULL
                       OR n.sizeBytes != o.sizeBytes
                       OR n.category != o.category
                       OR n.subcategory != o.subcategory
                    UNION ALL
                    SELECT
                        n.pathId, n.path,
                        NULL, NULL, NULL,
                        n.sizeBytes, n.category, n.subcategory
                    FROM newRows n
                    LEFT JOIN oldRows o ON o.pathId = n.pathId
                    WHERE o.pathId IS NULL
                    """,
                arguments: subtreeArguments + [trackedPathIdString, stagingSessionId]
            )

            let changes = changeRows.compactMap { row -> WorkingSetFileChange? in
                guard let pathId: Int64 = row["pathId"], let path: String = row["path"] else { return nil }
                return WorkingSetFileChange(
                    pathId: pathId,
                    path: path,
                    old: Self.workingSetFileState(
                        category: row["oldCategory"],
                        subcategory: row["oldSubcategory"],
                        sizeBytes: row["oldSize"]
                    ),
                    new: Self.workingSetFileState(
                        category: row["newCategory"],
                        subcategory: row["newSubcategory"],
                        sizeBytes: row["newSize"]
                    )
                )
            }

            try db.execute(
                sql: """
                    INSERT INTO pathClassification (pathId, category, subcategory)
                    SELECT p.id,
                           (SELECT code FROM classificationName WHERE name = s.category),
                           (SELECT code FROM classificationName WHERE name = s.subcategory)
                    FROM workingSetRefreshStaging s
                    CROSS JOIN dirs d ON d.path = s.dir
                    CROSS JOIN paths p ON p.dirId = d.id AND p.name = s.name
                    WHERE s.sessionId = ?
                    ON CONFLICT(pathId) DO UPDATE SET
                        category = excluded.category,
                        subcategory = excluded.subcategory
                    """,
                arguments: [stagingSessionId]
            )

            try db.execute(
                sql: """
                    DELETE FROM workingSetEntry
                    WHERE trackedPathKey = \(Self.workingSetKeySQL)
                      AND pathId IN (SELECT id FROM (\(Self.subtreePathsSQL)))
                    """,
                arguments: [trackedPathIdString] + subtreeArguments
            )

            let workingSetKey = try Self.workingSetKey(trackedPathId: trackedPathIdString, db: db)
            try db.execute(
                sql: """
                    INSERT INTO workingSetEntry (trackedPathKey, pathId, sizeBytes)
                    SELECT ?, p.id, MAX(s.sizeBytes)
                    FROM workingSetRefreshStaging s
                    CROSS JOIN dirs d ON d.path = s.dir
                    CROSS JOIN paths p ON p.dirId = d.id AND p.name = s.name
                    WHERE s.sessionId = ?
                    GROUP BY p.id
                    ON CONFLICT(trackedPathKey, pathId) DO UPDATE SET
                        sizeBytes = excluded.sizeBytes
                    """,
                arguments: [workingSetKey, stagingSessionId]
            )
            if db.changesCount > 0 {
                try Self.touchWorkingSet(key: workingSetKey, updatedAt: updatedAt, db: db)
            }

            let deltas = try Self.applyWorkingSetChanges(
                changes,
                trackedPathId: trackedPathIdString,
                updatedAt: updatedAt,
                db: db
            )

            try db.execute(
                sql: "DELETE FROM workingSetRefreshStaging WHERE sessionId = ?",
                arguments: [stagingSessionId]
            )

            return deltas
        }
    }

    func upsertGrowthJournalBuckets(
        trackedPathId: UUID,
        bucketStart: Date,
        deltas: [JournalDeltaKey: Int64],
        source: GrowthJournalBucket.Source = .watch,
        observedSince: Date? = nil
    ) async throws {
        try await upsertGrowthJournalBuckets(
            trackedPathId: trackedPathId,
            deltasByBucketStart: [bucketStart: deltas],
            source: source,
            observedSince: observedSince
        )
    }

    /// Writes many buckets in one transaction.
    func upsertGrowthJournalBuckets(
        trackedPathId: UUID,
        deltasByBucketStart: [Date: [JournalDeltaKey: Int64]],
        source: GrowthJournalBucket.Source,
        observedSince: Date? = nil
    ) async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        guard deltasByBucketStart.values.contains(where: { !$0.isEmpty }) else { return }

        let trackedPathIdString = trackedPathId.uuidString

        try await dbPool.write { db in
            try Self.upsertGrowthJournalBucketRows(
                trackedPathId: trackedPathIdString,
                deltasByBucketStart: deltasByBucketStart,
                source: source,
                observedSince: observedSince,
                db: db
            )
        }
    }

    private static func upsertGrowthJournalBucketRows(
        trackedPathId trackedPathIdString: String,
        deltasByBucketStart: [Date: [JournalDeltaKey: Int64]],
        source: GrowthJournalBucket.Source,
        observedSince: Date?,
        db: Database
    ) throws {
        let statement = try db.makeStatement(
            sql: """
                INSERT INTO growthJournalBucket
                    (trackedPathId, bucketStart, category, subcategory, deltaBytes, source, observedSince, unitKey)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(trackedPathId, bucketStart, category, subcategory, source, unitKey)
                DO UPDATE SET
                    deltaBytes = deltaBytes + excluded.deltaBytes,
                    observedSince = COALESCE(observedSince, excluded.observedSince)
                """
        )

        for (bucketStart, deltas) in deltasByBucketStart {
            for (key, deltaBytes) in deltas where deltaBytes != 0 {
                try statement.execute(arguments: [
                    trackedPathIdString,
                    bucketStart,
                    key.category.rawValue,
                    key.subcategory?.rawValue ?? "",
                    deltaBytes,
                    source.rawValue,
                    observedSince,
                    key.unitKey
                ])
            }
        }
    }

    func fetchGrowthJournalBuckets(
        trackedPathId: UUID,
        since: Date? = nil
    ) async throws -> [GrowthJournalBucket] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let trackedPathIdString = trackedPathId.uuidString

        return try await dbPool.read { db in
            if let since {
                return try GrowthJournalBucket.fetchAll(
                    db,
                    sql: """
                        SELECT *
                        FROM growthJournalBucket
                        WHERE trackedPathId = ? AND bucketStart >= ?
                        ORDER BY bucketStart ASC
                        """,
                    arguments: [trackedPathIdString, since]
                )
            }

            return try GrowthJournalBucket.fetchAll(
                db,
                sql: """
                    SELECT *
                    FROM growthJournalBucket
                    WHERE trackedPathId = ?
                    ORDER BY bucketStart ASC
                    """,
                arguments: [trackedPathIdString]
            )
        }
    }

    /// Signed journal totals per (category, subcategory, unit) for buckets in
    /// `(from, to]`, across every source. A full scan uses this to compute the
    /// residual its authoritative delta adds on top of what is already recorded.
    func fetchGrowthJournalTotalsByKey(
        trackedPathId: UUID,
        from: Date,
        to: Date
    ) async throws -> [JournalDeltaKey: Int64] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let trackedPathIdString = trackedPathId.uuidString

        return try await dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT category, subcategory, unitKey, COALESCE(SUM(deltaBytes), 0) AS totalDelta
                    FROM growthJournalBucket
                    WHERE trackedPathId = ? AND bucketStart > ? AND bucketStart <= ?
                    GROUP BY category, subcategory, unitKey
                    """,
                arguments: [trackedPathIdString, from, to]
            )

            var result: [JournalDeltaKey: Int64] = [:]
            for row in rows {
                guard
                    let rawCategory: String = row["category"],
                    let category = GrowthCategory(rawValue: rawCategory)
                else {
                    continue
                }

                let rawSubcategory: String? = row["subcategory"]
                let subcategory = rawSubcategory.flatMap { GrowthSubcategory(rawValue: $0) }
                let totalDelta: Int64 = row["totalDelta"] ?? 0
                let unitKey: String = row["unitKey"] ?? ""
                result[
                    JournalDeltaKey(category: category, subcategory: subcategory, unitKey: unitKey),
                    default: 0
                ] += totalDelta
            }

            return result
        }
    }

    /// Journal activity for the change feed, pre-aggregated in SQL into
    /// 30-minute slots per (unit, category, subcategory, source) across all
    /// given tracked paths. Bounded by slot count, not by bucket count.
    func fetchJournalSlots(trackedPathIds: [UUID], since: Date) async throws -> [JournalSlot] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }
        guard !trackedPathIds.isEmpty else { return [] }

        return try await dbPool.read { db in
            try Self.fetchJournalSlots(db: db, trackedPathIds: trackedPathIds, since: since)
        }
    }

    /// Synchronous core of `fetchJournalSlots`, mapped to `Sendable` values
    /// inside the read (docs/lessons.md, 2026-06-02).
    static func fetchJournalSlots(db: Database, trackedPathIds: [UUID], since: Date) throws -> [JournalSlot] {
        guard !trackedPathIds.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: trackedPathIds.count).joined(separator: ",")
        var arguments: [DatabaseValueConvertible?] = trackedPathIds.map { $0.uuidString }
        arguments.append(since)
        return try journalSlots(
            db: db,
            condition: "trackedPathId IN (\(placeholders)) AND bucketStart >= ?",
            arguments: StatementArguments(arguments)
        )
    }

    /// Slots of every tracked path before `cutoff`: what a prune folds into the
    /// checkpoints before it deletes them.
    static func fetchJournalSlots(db: Database, before cutoff: Date) throws -> [JournalSlot] {
        try journalSlots(db: db, condition: "bucketStart < ?", arguments: [cutoff])
    }

    /// Slots of every tracked path in `[start, end)`.
    static func fetchJournalSlots(db: Database, from start: Date, before end: Date) throws -> [JournalSlot] {
        try journalSlots(db: db, condition: "bucketStart >= ? AND bucketStart < ?", arguments: [start, end])
    }

    private static func journalSlots(
        db: Database,
        condition: String,
        arguments: StatementArguments
    ) throws -> [JournalSlot] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT
                    unitKey,
                    category,
                    subcategory,
                    source,
                    CAST(CAST(strftime('%s', bucketStart) AS INTEGER) / \(JournalSlot.slotSeconds) AS INTEGER) AS slot,
                    SUM(deltaBytes) AS netBytes,
                    SUM(ABS(deltaBytes)) AS grossBytes,
                    MIN(bucketStart) AS firstAt,
                    MIN(observedSince) AS observedSince
                FROM growthJournalBucket
                WHERE \(condition)
                GROUP BY unitKey, category, subcategory, source, slot
                """,
            arguments: arguments
        )

        return rows.compactMap { row -> JournalSlot? in
            guard let firstAt: Date = row["firstAt"] else { return nil }
            let rawSource: String = row["source"] ?? GrowthJournalBucket.Source.watch.rawValue
            return JournalSlot(
                unitKey: row["unitKey"] ?? "",
                category: row["category"] ?? "",
                subcategory: row["subcategory"] ?? "",
                source: GrowthJournalBucket.Source(rawValue: rawSource) ?? .watch,
                slot: row["slot"] ?? 0,
                netBytes: row["netBytes"] ?? 0,
                grossBytes: row["grossBytes"] ?? 0,
                firstAt: firstAt,
                observedSince: row["observedSince"]
            )
        }
    }

    /// The volume free space each complete snapshot of this path recorded,
    /// oldest first. Snapshots without a recorded value are left out.
    func fetchRecordedFreeSpace(trackedPathId: UUID) async throws -> [FreeSpaceRecord] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT createdAt, freeBytes FROM snapshot
                    WHERE trackedPathId = ? AND lifecycle = ? AND freeBytes IS NOT NULL
                    ORDER BY createdAt ASC, id ASC
                    """,
                arguments: [trackedPathId.uuidString, Snapshot.Lifecycle.complete.rawValue]
            ).map { FreeSpaceRecord(recordedAt: $0["createdAt"], freeBytes: $0["freeBytes"]) }
        }
    }

    /// When the oldest complete snapshot of the given paths was taken: the
    /// start of the change history. Nil when none of them has one.
    func fetchOldestCompleteSnapshotDate(trackedPathIds: [UUID]) async throws -> Date? {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }
        guard !trackedPathIds.isEmpty else { return nil }
        let placeholders = Array(repeating: "?", count: trackedPathIds.count).joined(separator: ",")
        var arguments: [DatabaseValueConvertible?] = trackedPathIds.map { $0.uuidString }
        arguments.append(Snapshot.Lifecycle.complete.rawValue)

        return try await dbPool.read { db in
            try Date.fetchOne(
                db,
                sql: """
                    SELECT MIN(createdAt) FROM snapshot
                    WHERE trackedPathId IN (\(placeholders)) AND lifecycle = ?
                    """,
                arguments: StatementArguments(arguments)
            )
        }
    }

    func fetchGrowthJournalTotalsByCategory(
        trackedPathId: UUID,
        since: Date
    ) async throws -> [GrowthCategory: Int64] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let trackedPathIdString = trackedPathId.uuidString

        return try await dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT category, COALESCE(SUM(deltaBytes), 0) AS totalDelta
                    FROM growthJournalBucket
                    WHERE trackedPathId = ? AND bucketStart >= ?
                    GROUP BY category
                    """,
                arguments: [trackedPathIdString, since]
            )

            var result: [GrowthCategory: Int64] = [:]
            for row in rows {
                guard
                    let rawCategory: String = row["category"],
                    let category = GrowthCategory(rawValue: rawCategory)
                else {
                    continue
                }

                let totalDelta: Int64 = row["totalDelta"] ?? 0
                result[category] = totalDelta
            }

            return result
        }
    }

    /// Deletes the journal before `cutoff`. Every place's count is folded over
    /// those buckets and saved as its checkpoint, so the change list counts on
    /// from where the deleted history left off. A run that crosses the cutoff
    /// stays whole in the journal until a later prune, so it counts on the day
    /// it started like in the full history.
    ///
    /// The range goes in one-day transactions, oldest first, each folding and
    /// deleting its day together. A run that crosses a day edge is held with
    /// the rest of its start day and folds whole in the next transaction.
    func pruneGrowthJournalBuckets(olderThan cutoff: Date, calendar: Calendar = .current) async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let oldest = try await dbPool.read { db in
            try Date.fetchOne(db, sql: "SELECT MIN(bucketStart) FROM growthJournalBucket")
        }
        var edges: [Date] = []
        if let oldest {
            var edge = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: oldest))
            while let next = edge, next < cutoff {
                edges.append(next)
                edge = calendar.date(byAdding: .day, value: 1, to: next)
            }
        }

        for edge in edges {
            try await dbPool.write { db in
                try Self.pruneJournalRange(db: db, before: edge, finalCutoff: nil, calendar: calendar)
            }
        }
        try await dbPool.write { db in
            try Self.pruneJournalRange(db: db, before: cutoff, finalCutoff: cutoff, calendar: calendar)
        }
    }

    private static func pruneJournalRange(
        db: Database,
        before edge: Date,
        finalCutoff: Date?,
        calendar: Calendar
    ) throws {
        let saved = try Self.fetchJournalCheckpoints(db: db)
        let carries = Dictionary(uniqueKeysWithValues: saved.map { ($0.unitKey, $0.state) })
        let before = try Self.fetchJournalSlots(db: db, before: edge)
        let following = try Self.fetchJournalSlots(
            db: db,
            from: edge,
            before: edge.addingTimeInterval(Self.pruneRunLookahead)
        )
        let held = EpisodeBuilder.heldRunStarts(
            before: before,
            following: following,
            wholeDayIn: finalCutoff == nil ? calendar : nil
        )
        let foldable = before.filter { slot in held[slot.unitKey].map { slot.firstAt < $0 } ?? true }
        let counts = EpisodeBuilder.foldedCounts(slots: foldable, carries: carries, calendar: calendar)
        let expiry = finalCutoff.map {
            calendar.date(byAdding: .day, value: -EpisodeBuilder.checkpointExpiryDays, to: $0) ?? $0
        }
        let checkpoints = counts.compactMap { unitKey, state -> JournalCheckpoint? in
            guard let checkpoint = JournalCheckpoint(unitKey: unitKey, asOf: edge, state: state),
                  expiry.map({ checkpoint.lastActiveDay >= $0 }) ?? true else { return nil }
            return checkpoint
        }
        if finalCutoff != nil {
            try Self.replaceJournalCheckpoints(checkpoints, db: db)
        } else {
            let savedByKey = Dictionary(uniqueKeysWithValues: saved.map { ($0.unitKey, $0) })
            let keptKeys = Set(checkpoints.map(\.unitKey))
            for unitKey in savedByKey.keys where !keptKeys.contains(unitKey) {
                try db.execute(sql: "DELETE FROM growthJournalCheckpoint WHERE unitKey = ?", arguments: [unitKey])
            }
            let changed = checkpoints.filter { savedByKey[$0.unitKey]?.state != $0.state }
            if !changed.isEmpty {
                let statement = try db.makeStatement(sql: """
                    INSERT OR REPLACE INTO growthJournalCheckpoint
                        (unitKey, asOf, countBytes, grossBytes, countStartDay, lastActiveDay)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """)
                for checkpoint in changed {
                    try statement.execute(arguments: [
                        checkpoint.unitKey,
                        checkpoint.asOf,
                        checkpoint.countBytes,
                        checkpoint.grossBytes,
                        checkpoint.countStartDay,
                        checkpoint.lastActiveDay
                    ])
                }
            }
        }
        try db.execute(sql: """
            CREATE TEMP TABLE IF NOT EXISTS pruneHold (
                unitKey TEXT PRIMARY KEY,
                holdFrom DATETIME NOT NULL
            ) WITHOUT ROWID
            """)
        try db.execute(sql: "DELETE FROM pruneHold")
        for (unitKey, start) in held {
            try db.execute(
                sql: "INSERT INTO pruneHold (unitKey, holdFrom) VALUES (?, ?)",
                arguments: [unitKey, start]
            )
        }
        try db.execute(
            sql: """
                DELETE FROM growthJournalBucket
                WHERE bucketStart < COALESCE(
                    (SELECT holdFrom FROM pruneHold WHERE pruneHold.unitKey = growthJournalBucket.unitKey),
                    ?
                )
                """,
            arguments: [edge]
        )
        try db.execute(sql: "DELETE FROM pruneHold")
        try db.execute(
            sql: "DELETE FROM growthJournalDetail WHERE bucketStart < ?",
            arguments: [edge]
        )
    }

    private static let pruneRunLookahead: TimeInterval = 2 * 60 * 60

    func clearRealtimeData(trackedPathId: UUID? = nil) async throws {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        let trackedPathIdString = trackedPathId?.uuidString

        try await dbPool.write { db in
            if let trackedPathIdString {
                try Self.deleteJournalCheckpoints(trackedPathId: trackedPathIdString, db: db)
                try Self.clearWorkingSetRows(trackedPathId: trackedPathIdString, db: db)
                try db.execute(
                    sql: "DELETE FROM workingSetTrackedPath WHERE trackedPathId = ?",
                    arguments: [trackedPathIdString]
                )
                try db.execute(
                    sql: "DELETE FROM workingSetCategoryTotal WHERE trackedPathId = ?",
                    arguments: [trackedPathIdString]
                )
                try db.execute(
                    sql: "DELETE FROM growthJournalBucket WHERE trackedPathId = ?",
                    arguments: [trackedPathIdString]
                )
            } else {
                try db.execute(sql: "DELETE FROM workingSetEntry")
                try db.execute(sql: "DELETE FROM workingSetTrackedPath")
                try db.execute(sql: "DELETE FROM workingSetCategoryTotal")
                try db.execute(sql: "DELETE FROM growthJournalBucket")
                try Self.deleteJournalCheckpoints(db: db)
            }
            try Self.deleteJournalDetail(trackedPathId: trackedPathIdString, db: db)
            try Self.clearDrilldownIndex(trackedPathId: trackedPathIdString, db: db)
        }
    }

    /// Normalizes a file path for consistent storage
    /// - Removes trailing slash (unless it's just "/")
    /// - Case is preserved for display. `dirs.path` and `paths.name` use COLLATE NOCASE, so
    ///   SQLite matches case-insensitively; Swift dictionary lookups must key by the
    ///   requested spelling (see `fetchPathIds`) rather than assuming stored case matches.
    static func normalizePath(_ path: String) -> String {
        if path == "/" {
            return path
        }
        return path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    static func pathPrefixUpperBound(_ prefix: String) -> String {
        let normalizedPrefix = prefix.hasSuffix("/") ? prefix : prefix + "/"
        if normalizedPrefix == "/" {
            return "0"
        }
        return String(normalizedPrefix.dropLast()) + "0"
    }

    private struct ResolvedPathClassification {
        let category: GrowthCategory
        let subcategory: GrowthSubcategory?
    }

    private func upsertPathClassifications(
        pathIdByPath: [String: Int64],
        classificationsByPath: [String: ResolvedPathClassification]? = nil,
        db: Database
    ) throws {
        guard !pathIdByPath.isEmpty else { return }

        let cache = Self.classificationNameCache
        var names = try cache.names(db)
        var rows: [(pathId: Int64, category: Int64, subcategory: Int64)] = []
        rows.reserveCapacity(pathIdByPath.count)
        for (path, pathId) in pathIdByPath {
            let resolved = classificationsByPath?[path]
                ?? ResolvedPathClassification(
                    category: GrowthCategory.categorize(path: path),
                    subcategory: GrowthCategory.subcategorize(path: path)
                )
            let categoryName = resolved.category.rawValue
            let subcategoryName = resolved.subcategory?.rawValue ?? ""
            let category = try cache.code(name: categoryName, names: &names, db: db)
            let subcategory = try cache.code(name: subcategoryName, names: &names, db: db)
            rows.append((pathId: pathId, category: category, subcategory: subcategory))
        }

        let chunkSize = 500
        for startIndex in stride(from: 0, to: rows.count, by: chunkSize) {
            let endIndex = min(startIndex + chunkSize, rows.count)
            let chunk = rows[startIndex..<endIndex]
            let valuePlaceholders = Array(repeating: "(?,?,?)", count: chunk.count).joined(separator: ",")
            let sql = """
                INSERT INTO pathClassification (pathId, category, subcategory)
                VALUES \(valuePlaceholders)
                ON CONFLICT(pathId) DO UPDATE SET
                    category = excluded.category,
                    subcategory = excluded.subcategory
                """
            var args: [DatabaseValueConvertible?] = []
            args.reserveCapacity(chunk.count * 3)
            for row in chunk {
                args.append(row.pathId)
                args.append(row.category)
                args.append(row.subcategory)
            }
            try db.execute(sql: sql, arguments: StatementArguments(args))
        }
    }

    private func getOrCreatePathId(path: String, db: Database) throws -> Int64 {
        let normalizedPath = Self.normalizePath(path)
        if let id = try Self.insertPath(normalizedPath, db: db) {
            try upsertPathClassifications(pathIdByPath: [normalizedPath: id], db: db)
            return id
        }
        throw DatabaseError.notInitialized
    }

    private func fetchPathIds(
        for paths: [String],
        classificationsByPath: [String: ResolvedPathClassification]? = nil,
        db: Database
    ) throws -> [String: Int64] {
        guard !paths.isEmpty else { return [:] }

        let normalizedPaths = Set(paths.map { Self.normalizePath($0) }).sorted()
        let pathChunkSize = 500

        var result: [String: Int64] = [:]
        result.reserveCapacity(normalizedPaths.count)

        for startIndex in stride(from: 0, to: normalizedPaths.count, by: pathChunkSize) {
            let endIndex = min(startIndex + pathChunkSize, normalizedPaths.count)
            let chunk = Array(normalizedPaths[startIndex..<endIndex])
            let pathValues = StatementArguments(Self.pathValueArguments(chunk))
            var seenDirs = Set<String>()
            let dirs = chunk.map { Self.splitPath($0).dir }.filter { seenDirs.insert($0).inserted }
            try db.execute(
                sql: "INSERT OR IGNORE INTO dirs (path) VALUES \(Array(repeating: "(?)", count: dirs.count).joined(separator: ", "))",
                arguments: StatementArguments(dirs)
            )
            try db.execute(
                sql: """
                    \(Self.pathValuesSQL(count: chunk.count))
                    INSERT OR IGNORE INTO paths (dirId, name)
                    SELECT d.id, input.name
                    FROM input
                    CROSS JOIN dirs d ON d.path = input.dir
                    """,
                arguments: pathValues
            )
            let rows = try Row.fetchAll(
                db,
                sql: """
                    \(Self.pathValuesSQL(count: chunk.count))
                    SELECT p.id AS id, input.dir || input.name AS path
                    FROM input
                    CROSS JOIN dirs d ON d.path = input.dir
                    CROSS JOIN paths p ON p.dirId = d.id AND p.name = input.name
                    """,
                arguments: pathValues
            )

            for row in rows {
                guard
                    let requestedPath: String = row["path"],
                    let pathId: Int64 = row["id"]
                else {
                    continue
                }
                result[requestedPath] = pathId
            }
        }

        try upsertPathClassifications(
            pathIdByPath: result,
            classificationsByPath: classificationsByPath,
            db: db
        )
        return result
    }

    static func applyWorkingSetCategoryDeltas(
        _ deltasByCategory: [GrowthCategory: Int64],
        trackedPathId: String,
        updatedAt: Date,
        db: Database
    ) throws {
        let categoryDeltas = deltasByCategory.filter { $0.value != 0 }
        guard !categoryDeltas.isEmpty else { return }

        let upsert = try db.makeStatement(sql: """
            INSERT INTO workingSetCategoryTotal (trackedPathId, category, totalBytes, updatedAt)
            VALUES (?, ?, MAX(0, ?), ?)
            ON CONFLICT(trackedPathId, category) DO UPDATE SET
                totalBytes = MAX(0, workingSetCategoryTotal.totalBytes + ?),
                updatedAt = excluded.updatedAt
            """)
        let delete = try db.makeStatement(sql: """
            DELETE FROM workingSetCategoryTotal
            WHERE trackedPathId = ? AND totalBytes <= 0
            """)

        for (category, deltaBytes) in categoryDeltas where deltaBytes != 0 {
            try upsert.execute(arguments: [trackedPathId, category.rawValue, deltaBytes, updatedAt, deltaBytes])
        }

        try delete.execute(arguments: [trackedPathId])
    }
}

// MARK: - Delta Calculation

extension DatabaseManager {

    /// Calculates deltas between two snapshots using SQL FULL OUTER JOIN
    ///
    /// Returns paths that changed in size between the two snapshots, sorted by
    /// absolute change magnitude (largest changes first). Unchanged paths are
    /// filtered out at the SQL level for performance.
    ///
    /// - Parameters:
    ///   - beforeId: The earlier snapshot ID
    ///   - afterId: The later snapshot ID
    /// - Returns: Array of Deltas sorted by |changeBytes| descending
    /// - Throws: DatabaseError.notInitialized if database not ready
    func calculateDeltas(beforeId: Int64, afterId: Int64) async throws -> [Delta] {
        guard let dbPool = dbPool else {
            throw DatabaseError.notInitialized
        }

        return try await dbPool.read { db in
            // SQLite doesn't support FULL OUTER JOIN, so we use UNION of LEFT JOINs
            // - First LEFT JOIN: all entries from 'before' snapshot with matching 'after' entries
            // - Second LEFT JOIN: entries only in 'after' snapshot (excluding matches)
            // - COLLATE NOCASE: macOS filesystem is case-insensitive
            // - COALESCE: treat NULL sizes as 0 for arithmetic
            // - Wrap in CTE to filter unchanged items after UNION
            let query = """
            WITH combined AS (
                SELECT
                    pBefore.path as path,
                    beforeEntry.sizeBytes as oldSizeBytes,
                    afterEntry.sizeBytes as newSizeBytes,
                    COALESCE(afterEntry.sizeBytes, 0) - COALESCE(beforeEntry.sizeBytes, 0) as changeBytes
                FROM snapshotEntry AS beforeEntry INDEXED BY idx_snapshotEntry_snapshotId_pathId
                JOIN pathText pBefore ON pBefore.id = beforeEntry.pathId
                LEFT JOIN snapshotEntry AS afterEntry INDEXED BY idx_snapshotEntry_snapshotId_pathId
                    ON beforeEntry.pathId = afterEntry.pathId
                    AND afterEntry.snapshotId = ?
                WHERE beforeEntry.snapshotId = ?
                UNION ALL
                SELECT
                    pAfter.path as path,
                    beforeEntry.sizeBytes as oldSizeBytes,
                    afterEntry.sizeBytes as newSizeBytes,
                    COALESCE(afterEntry.sizeBytes, 0) - COALESCE(beforeEntry.sizeBytes, 0) as changeBytes
                FROM snapshotEntry AS afterEntry INDEXED BY idx_snapshotEntry_snapshotId_pathId
                JOIN pathText pAfter ON pAfter.id = afterEntry.pathId
                LEFT JOIN snapshotEntry AS beforeEntry INDEXED BY idx_snapshotEntry_snapshotId_pathId
                    ON afterEntry.pathId = beforeEntry.pathId
                    AND beforeEntry.snapshotId = ?
                WHERE afterEntry.snapshotId = ?
                    AND beforeEntry.pathId IS NULL
            )
            SELECT * FROM combined
            WHERE changeBytes != 0
            ORDER BY ABS(changeBytes) DESC
            """

            let deltas = try Delta.fetchAll(db, sql: query, arguments: [afterId, beforeId, beforeId, afterId])

            return deltas
        }
    }
}

// MARK: - Custom Errors

extension DatabaseManager {
    /// What the alert says when Prunr cannot open its data at launch.
    static func startupFailureText(_ error: any Error, freeBytes: Int64?) -> String {
        if case DatabaseError.insufficientDiskForMigration(let required, _) = error {
            return "Prunr needs about \(formattedBytes(required)) of free disk space to update its data. Free up some space and open Prunr again. Your history is kept."
        }
        if DiskFull.isCause(of: error, freeBytes: freeBytes) {
            return "Your disk is full. Free up some space and open Prunr again. Your history is kept."
        }
        return "The database failed to initialize: \(error.localizedDescription)\n\nTry relaunching the app. If the problem persists, delete ~/Library/Application Support/Prunr and relaunch."
    }

    enum DatabaseError: Error, LocalizedError {
        case directoryNotFound
        case notInitialized
        case pathLookupFailed(String)
        case snapshotVanished(Int64)
        case workingSetKeyMissing(String)
        case classificationNameMissing(String)
        case insufficientDiskForMigration(required: Int64, available: Int64)

        var errorDescription: String? {
            switch self {
            case .directoryNotFound:
                return "Could not find Application Support directory"
            case .notInitialized:
                return "Database has not been initialized"
            case .pathLookupFailed(let path):
                return "Failed to resolve path ID for: \(path)"
            case .snapshotVanished(let id):
                return "Snapshot \(id) vanished before it could be published"
            case .workingSetKeyMissing(let trackedPathId):
                return "No working-set key for tracked path \(trackedPathId)"
            case .classificationNameMissing(let name):
                return "No classification code for \(name)"
            case .insufficientDiskForMigration(let required, let available):
                return "Not enough free disk space to upgrade the database: needs \(required) bytes, \(available) available"
            }
        }
    }
}
