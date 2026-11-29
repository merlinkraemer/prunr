import XCTest
import GRDB
@testable import Prunr

/// Journal writes keyed by place (unit), the multi-path feed read, the
/// update-day upgrade and the read cost of the change list.
final class ChangeFeedStoreTests: PrunrTestCase {
    private static let mb: Int64 = 1_024 * 1_024
    private static let home = UnitResolver.defaultHome

    private static func floorToMinute(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: floor(date.timeIntervalSinceReferenceDate / 60) * 60)
    }

    /// Whole-second "now", so dates round-trip through SQLite exactly.
    private static func wholeSecondNow() -> Date {
        Date(timeIntervalSinceReferenceDate: floor(Date().timeIntervalSinceReferenceDate))
    }

    private func journalBuckets(_ trackedPathId: UUID) async throws -> [GrowthJournalBucket] {
        try await DatabaseManager.shared.fetchGrowthJournalBuckets(trackedPathId: trackedPathId)
    }

    // MARK: - Write paths

    /// A watcher refresh of a new file writes exactly one bucket, keyed by the
    /// file's unit.
    func testWatcherRefreshWritesOneUnitKeyedBucketForNewFile() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let tempDirectory = try self.createTrackedPathDirectory(named: "PrunrUnitWatch")
            defer { try? FileManager.default.removeItem(at: tempDirectory) }

            let existing = tempDirectory.appendingPathComponent("existing.txt")
            try Data(repeating: 0x01, count: 128).write(to: existing)
            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [ScanResult(path: existing.path, sizeBytes: 128)]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(from: snapshotId, trackedPathId: trackedPathId)

            let newFile = tempDirectory.appendingPathComponent("new.iso")
            try Data(repeating: 0x02, count: 64 * 1_024).write(to: newFile)

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")
            let result = await RecentChangeService.shared.refreshChangedPaths([newFile], trackedPath: trackedPath)
            guard case .updated(let deltas) = result else {
                XCTFail("a new file should update incrementally")
                return
            }

            let expectedUnit = UnitResolver.resolve(path: newFile.path)
            XCTAssertFalse(expectedUnit.isEmpty)
            XCTAssertEqual(Set(deltas.keys.map(\.unitKey)), [expectedUnit])

            let buckets = try await self.journalBuckets(trackedPathId)
            XCTAssertEqual(buckets.count, 1)
            XCTAssertEqual(buckets.first?.unitKey, expectedUnit)
            XCTAssertEqual(buckets.first?.source, .watch)
            XCTAssertEqual(buckets.first?.deltaBytes, try self.diskUsageBytes(at: newFile))
        }
    }

    /// The watcher's single-file path for a new item under ~/Downloads writes one
    /// "download" bucket, and the feed lists it under today. No file is created
    /// in the real Downloads folder: the working set is fed a synthetic entry.
    func testNewDownloadIsRecordedAndListedUnderToday() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let homeURL = URL(fileURLWithPath: Self.home, isDirectory: true)
            let trackedPath = TrackedPath(id: trackedPathId, url: homeURL, displayName: "Home")
            let name = "prunr-fixture-\(UUID().uuidString.prefix(8)).iso"
            let path = homeURL.appendingPathComponent("Downloads/\(name)").path
            let size = 2_048 * Self.mb
            let now = Date()

            let deltas = try await DatabaseManager.shared.replaceWorkingSetFile(
                trackedPathId: trackedPathId,
                entry: ScanResult(path: path, sizeBytes: size),
                updatedAt: now
            )
            try await GrowthJournalService.shared.recordDeltas(trackedPath: trackedPath, deltas: deltas, at: now)

            let expectedUnit = "download|\(path)"
            let buckets = try await self.journalBuckets(trackedPathId)
            XCTAssertEqual(buckets.count, 1)
            XCTAssertEqual(buckets.first?.unitKey, expectedUnit)
            XCTAssertEqual(buckets.first?.category, GrowthCategory.downloads.rawValue)

            let feed = try await GrowthJournalService.shared.changeFeed(trackedPaths: [trackedPath], now: now)
            let day = try XCTUnwrap(feed.days.first)
            XCTAssertEqual(day.day, Calendar.current.startOfDay(for: now))
            let episode = try XCTUnwrap(day.episodes.first)
            XCTAssertEqual(episode.title, "Downloads · \(name)")
            XCTAssertEqual(episode.netBytes, size)
            XCTAssertEqual(episode.rootPath, path)
            XCTAssertEqual(episode.time, Self.floorToMinute(now))
        }
    }

    /// Subtree refreshes group their deltas by `prunr_unit(path)` in SQL, so the
    /// function must be registered on the pool's connections.
    func testSubtreeRefreshGroupsDeltasByUnitInSQL() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let downloads = URL(fileURLWithPath: Self.home, isDirectory: true).appendingPathComponent("Downloads")
            let tag = UUID().uuidString.prefix(8)
            let folder = downloads.appendingPathComponent("prunr-fixture-\(tag)").path
            let single = downloads.appendingPathComponent("prunr-fixture-\(tag).iso").path

            let deltas = try await DatabaseManager.shared.replaceWorkingSetSubtree(
                trackedPathId: trackedPathId,
                rootPath: downloads.path,
                entries: [
                    ScanResult(path: "\(folder)/a.bin", sizeBytes: 100),
                    ScanResult(path: "\(folder)/nested/b.bin", sizeBytes: 200),
                    ScanResult(path: single, sizeBytes: 50)
                ]
            )

            var byUnit: [String: Int64] = [:]
            for (key, bytes) in deltas {
                byUnit[key.unitKey, default: 0] += bytes
            }
            XCTAssertEqual(byUnit, [
                "download|\(folder)": 300,
                "download|\(single)": 50
            ])
            XCTAssertEqual(UnitResolver.resolve(path: "\(folder)/nested/b.bin"), "download|\(folder)")
        }
    }

    // MARK: - Feed read

    func testFeedMergesTheSameUnitAcrossTrackedPaths() async throws {
        try await withEmptyTemporaryDatabase { firstId in
            let secondId = UUID()
            let first = TrackedPath(id: firstId, url: URL(fileURLWithPath: "/Volumes/A"), displayName: "A")
            let second = TrackedPath(id: secondId, url: URL(fileURLWithPath: "/Volumes/B"), displayName: "B")
            let unit = "place|/Users/tester/dev"
            let key = DatabaseManager.JournalDeltaKey(category: .developer, subcategory: nil, unitKey: unit)
            let now = Date()

            try await GrowthJournalService.shared.recordDeltas(trackedPath: first, deltas: [key: 1_200 * Self.mb], at: now)
            try await GrowthJournalService.shared.recordDeltas(trackedPath: second, deltas: [key: 800 * Self.mb], at: now)

            let slots = try await DatabaseManager.shared.fetchJournalSlots(
                trackedPathIds: [firstId, secondId],
                since: now.addingTimeInterval(-3_600)
            )
            XCTAssertEqual(slots.count, 1, "SQL pre-aggregation merges both paths into one slot")
            XCTAssertEqual(slots.first?.netBytes, 2_000 * Self.mb)
            XCTAssertEqual(slots.first?.grossBytes, 2_000 * Self.mb)

            let feed = try await GrowthJournalService.shared.changeFeed(trackedPaths: [first, second], now: now)
            XCTAssertEqual(feed.episodes.map(\.netBytes), [2_000 * Self.mb])

            let onlyFirst = try await GrowthJournalService.shared.changeFeed(trackedPaths: [first], now: now)
            XCTAssertEqual(onlyFirst.episodes.map(\.netBytes), [1_200 * Self.mb])
        }
    }

    func testSlotsCarryNetGrossAndEarliestMinute() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let trackedPath = TrackedPath(id: trackedPathId, url: URL(fileURLWithPath: "/Volumes/A"), displayName: "A")
            let key = DatabaseManager.JournalDeltaKey(category: .developer, subcategory: nil, unitKey: "place|/Users/tester/dev")
            // 10:05 and 10:20 share the 10:00 slot; 10:31 starts the next one.
            let base = Date(timeIntervalSince1970: TimeInterval(1_791_000_000 / 1_800 * 1_800))
            try await GrowthJournalService.shared.recordDeltas(trackedPath: trackedPath, deltas: [key: 4 * Self.mb], at: base.addingTimeInterval(5 * 60))
            try await GrowthJournalService.shared.recordDeltas(trackedPath: trackedPath, deltas: [key: -1 * Self.mb], at: base.addingTimeInterval(20 * 60))
            try await GrowthJournalService.shared.recordDeltas(trackedPath: trackedPath, deltas: [key: 2 * Self.mb], at: base.addingTimeInterval(31 * 60))

            let slots = try await DatabaseManager.shared.fetchJournalSlots(trackedPathIds: [trackedPathId], since: base)
                .sorted { $0.slot < $1.slot }
            XCTAssertEqual(slots.map(\.netBytes), [3 * Self.mb, 2 * Self.mb])
            XCTAssertEqual(slots.map(\.grossBytes), [5 * Self.mb, 2 * Self.mb])
            XCTAssertEqual(slots.map(\.firstAt), [base.addingTimeInterval(5 * 60), base.addingTimeInterval(31 * 60)])
            XCTAssertEqual(slots[1].slot - slots[0].slot, 1)
        }
    }

    // MARK: - This week: header, list and categories agree

    /// The header number equals the sum of this week's slots and the sum of
    /// the categories view's "this week" deltas, across several categories and
    /// two tracked paths, with growth, shrink, a legacy row and an old spike
    /// outside the week.
    func testHeaderEqualsWeekSlotsAndCategoryDeltas() async throws {
        try await withEmptyTemporaryDatabase { firstId in
            let secondId = UUID()
            let first = TrackedPath(id: firstId, url: URL(fileURLWithPath: "/Volumes/A"), displayName: "A")
            let second = TrackedPath(id: secondId, url: URL(fileURLWithPath: "/Volumes/B"), displayName: "B")
            let now = Self.wholeSecondNow()
            let day: TimeInterval = 24 * 60 * 60
            let gb = 1_024 * Self.mb
            let journal = GrowthJournalService.shared

            func key(_ category: GrowthCategory, _ unit: String) -> DatabaseManager.JournalDeltaKey {
                DatabaseManager.JournalDeltaKey(category: category, subcategory: nil, unitKey: unit)
            }

            try await journal.recordDeltas(trackedPath: first, deltas: [key(.developer, "place|/Users/tester/dev/acme"): 3 * gb], at: now.addingTimeInterval(-3_600))
            try await journal.recordDeltas(trackedPath: first, deltas: [key(.downloads, "download|/Users/tester/Downloads/a.iso"): 2 * gb], at: now.addingTimeInterval(-2 * day))
            try await journal.recordDeltas(trackedPath: first, deltas: [key(.cachesAndSystem, ""): -1 * gb], at: now.addingTimeInterval(-3 * day))
            try await journal.recordDeltas(trackedPath: second, deltas: [key(.mediaAndDocuments, "place|/Users/tester/Documents/Archive"): 500 * Self.mb], at: now.addingTimeInterval(-4 * day))
            try await journal.recordDeltas(trackedPath: second, deltas: [key(.developer, "place|/Users/tester/dev/acme"): -700 * Self.mb], at: now.addingTimeInterval(-2 * 3_600))
            // Outside the week: counted by nobody.
            try await journal.recordDeltas(trackedPath: second, deltas: [key(.developer, "place|/Users/tester/dev/old"): 9 * gb], at: now.addingTimeInterval(-9 * day))

            let expected = 3 * gb + 2 * gb - 1 * gb + 500 * Self.mb - 700 * Self.mb

            let feed = try await journal.changeFeed(trackedPaths: [first, second], now: now)
            let header = WeeklyChange(.loaded(feed), now: now)
            XCTAssertEqual(header, .bytes(expected))

            let slots = try await DatabaseManager.shared.fetchJournalSlots(
                trackedPathIds: [firstId, secondId],
                since: GrowthJournalService.weekStart(now: now)
            )
            XCTAssertEqual(slots.reduce(Int64(0)) { $0 + $1.netBytes }, expected)

            var categoryTotal: Int64 = 0
            for trackedPath in [first, second] {
                let stories = await journal.recentGrowthStories(trackedPath: trackedPath, now: now)
                categoryTotal += stories.values.reduce(Int64(0)) { $0 + $1.deltaBytes }
            }
            XCTAssertEqual(categoryTotal, expected)
        }
    }

    // MARK: - Upgrade day

    // MARK: - Checkpoints

    private static let place = "place|/Users/tester/dev/acme"

    private func utc() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func checkpoint(_ unitKey: String = ChangeFeedStoreTests.place) -> JournalCheckpoint {
        let day = utc().date(from: DateComponents(year: 2026, month: 10, day: 1))!
        return JournalCheckpoint(
            unitKey: unitKey,
            asOf: day,
            countBytes: 600 * 1_000_000,
            grossBytes: 700 * 1_000_000,
            countStartDay: day,
            lastActiveDay: day
        )
    }

    private func checkpointCount() async throws -> Int {
        let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
        return try await dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM growthJournalCheckpoint") ?? -1
        }
    }

    func testCheckpointsRoundTripAndReplaceTheOldRows() async throws {
        try await withEmptyTemporaryDatabase { _ in
            let first = self.checkpoint("place|/a")
            let second = self.checkpoint("place|/b")
            try await DatabaseManager.shared.replaceJournalCheckpoints([first, second])
            let stored = try await DatabaseManager.shared.fetchJournalCheckpoints()
            XCTAssertEqual(Set(stored.map(\.unitKey)), ["place|/a", "place|/b"])
            XCTAssertEqual(stored.first { $0.unitKey == "place|/a" }, first)

            try await DatabaseManager.shared.replaceJournalCheckpoints([second])
            let replaced = try await DatabaseManager.shared.fetchJournalCheckpoints()
            XCTAssertEqual(replaced, [second])
        }
    }

    private func seedBucket(trackedPathId: UUID, unitKey: String) async throws {
        let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
        try await dbPool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO growthJournalBucket
                        (trackedPathId, bucketStart, category, subcategory, deltaBytes, source, unitKey)
                    VALUES (?, ?, 'developer', '', 1000, 'watch', ?)
                    """,
                arguments: [trackedPathId.uuidString, Date(), unitKey]
            )
        }
    }

    func testPerPathClearKeepsOtherPathsCheckpoints() async throws {
        try await withEmptyTemporaryDatabase { pathA in
            let db = DatabaseManager.shared
            let pathB = UUID()
            let keyA = "place|/Volumes/A/dev"
            let keyB = "place|/Volumes/B/dev"
            let clears: [(String, () async throws -> Void)] = [
                ("per-path clear", { try await db.deleteGrowthJournalBuckets(trackedPathId: pathA) }),
                ("realtime clear of one path", { try await db.clearRealtimeData(trackedPathId: pathA) })
            ]
            try await self.seedBucket(trackedPathId: pathB, unitKey: keyB)
            for (name, clear) in clears {
                try await self.seedBucket(trackedPathId: pathA, unitKey: keyA)
                try await db.replaceJournalCheckpoints([self.checkpoint(keyA), self.checkpoint(keyB)])
                try await clear()
                let remaining = try await db.fetchJournalCheckpoints()
                XCTAssertEqual(remaining.map(\.unitKey), [keyB], name)
            }
        }
    }

    func testEveryJournalClearPathEmptiesTheCheckpoints() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let db = DatabaseManager.shared
            let clears: [(String, () async throws -> Void)] = [
                ("per-path clear", { try await db.deleteGrowthJournalBuckets(trackedPathId: trackedPathId) }),
                ("clear all", { try await db.deleteAllGrowthJournalBuckets() }),
                ("realtime clear", { try await db.clearRealtimeData() }),
                ("realtime clear of one path", { try await db.clearRealtimeData(trackedPathId: trackedPathId) })
            ]
            for (name, clear) in clears {
                try await self.seedBucket(trackedPathId: trackedPathId, unitKey: Self.place)
                try await db.replaceJournalCheckpoints([self.checkpoint()])
                let before = try await self.checkpointCount()
                XCTAssertEqual(before, 1, name)
                try await clear()
                let after = try await self.checkpointCount()
                XCTAssertEqual(after, 0, name)
            }
        }
    }

    func testCheckpointMigrationAddsTheEmptyTableAndKeepsHistory() throws {
        let directory = try createTrackedPathDirectory(named: "PrunrCheckpointMigration")
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try DatabaseQueue(path: directory.appendingPathComponent("prunr.sqlite").path)
        let migrator = DatabaseManager.makeMigrator()
        try migrator.migrate(queue, upTo: DatabaseManager.journalDetailMigrationIdentifier)
        try queue.write { db in
            XCTAssertFalse(try db.tableExists("growthJournalCheckpoint"))
            try db.execute(
                sql: """
                    INSERT INTO growthJournalBucket (trackedPathId, bucketStart, category, subcategory, deltaBytes, unitKey)
                    VALUES ('t', ?, 'other', '', 1000, 'place|/x')
                    """,
                arguments: [Date()]
            )
        }

        try migrator.migrate(queue)

        try queue.read { db in
            XCTAssertTrue(try db.tableExists("growthJournalCheckpoint"))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM growthJournalCheckpoint"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM growthJournalBucket"), 1)
        }
    }

    // MARK: - Prune keeps the count

    private static let mbDecimal: Int64 = 1_000_000

    private func at(_ day: Int, _ hour: Int, _ minute: Int = 0, from base: Date) -> Date {
        let midnight = utc().date(byAdding: .day, value: day, to: base)!
        return midnight.addingTimeInterval(TimeInterval(hour * 3_600 + minute * 60))
    }

    private func record(
        _ trackedPath: TrackedPath,
        _ date: Date,
        _ net: Int64,
        unit: String = ChangeFeedStoreTests.place
    ) async throws {
        let key = DatabaseManager.JournalDeltaKey(category: .developer, subcategory: nil, unitKey: unit)
        try await GrowthJournalService.shared.recordDeltas(trackedPath: trackedPath, deltas: [key: net], at: date)
    }

    private func memorySlot(_ date: Date, _ net: Int64, unit: String = ChangeFeedStoreTests.place) -> JournalSlot {
        JournalSlot(
            unitKey: unit,
            category: "developer",
            subcategory: "",
            source: .watch,
            slot: Int64(floor(date.timeIntervalSince1970 / Double(JournalSlot.slotSeconds))),
            netBytes: net,
            grossBytes: abs(net),
            firstAt: date,
            observedSince: nil
        )
    }

    private func rowKeys(_ feed: ChangeFeed) -> [String] {
        feed.episodes.map {
            "\($0.id) \($0.netBytes) \($0.grossBytes) \($0.buildingSince.map { String($0.timeIntervalSince1970) } ?? "-")"
        }.sorted()
    }

    private func trackedPath(_ id: UUID) -> TrackedPath {
        TrackedPath(id: id, url: URL(fileURLWithPath: "/Volumes/A"), displayName: "A")
    }

    private func augustFirst() -> Date {
        utc().date(from: DateComponents(year: 2026, month: 8, day: 1))!
    }

    func testPruneSavesTheCountOfTheDeletedDaysAndDeletesThem() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let path = self.trackedPath(trackedPathId)
            let base = self.augustFirst()
            let now = self.at(60, 20, from: base)
            for day in [5, 6, 7] {
                try await self.record(path, self.at(day, 10, from: base), 300 * Self.mbDecimal)
            }
            try await self.record(path, self.at(50, 10, from: base), 100 * Self.mbDecimal)

            await GrowthJournalService.shared.prune(retentionDays: 30, now: now, calendar: self.utc())

            let saved = try await DatabaseManager.shared.fetchJournalCheckpoints()
            let checkpoint = try XCTUnwrap(saved.first)
            XCTAssertEqual(saved.count, 1)
            XCTAssertEqual(checkpoint.unitKey, Self.place)
            XCTAssertEqual(checkpoint.countBytes, 900 * Self.mbDecimal)
            XCTAssertEqual(checkpoint.grossBytes, 900 * Self.mbDecimal)
            XCTAssertEqual(checkpoint.countStartDay, self.at(5, 0, from: base))
            XCTAssertEqual(checkpoint.lastActiveDay, self.at(7, 0, from: base))
            XCTAssertEqual(checkpoint.asOf, self.at(60 - 29, 0, from: base))
            let kept = try await DatabaseManager.shared.fetchGrowthJournalBuckets(trackedPathId: trackedPathId)
            XCTAssertEqual(kept.count, 1)
        }
    }

    func testPrunePastTheLineStartsTheCountOverAndDropsZeroCounts() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let path = self.trackedPath(trackedPathId)
            let base = self.augustFirst()
            let now = self.at(60, 20, from: base)
            let zero = "place|/Users/tester/zero"
            try await self.record(path, self.at(5, 10, from: base), 700 * Self.mbDecimal)
            try await self.record(path, self.at(6, 10, from: base), 700 * Self.mbDecimal)
            try await self.record(path, self.at(7, 10, from: base), 100 * Self.mbDecimal)
            try await self.record(path, self.at(5, 10, from: base), 300 * Self.mbDecimal, unit: zero)
            try await self.record(path, self.at(6, 10, from: base), -300 * Self.mbDecimal, unit: zero)

            await GrowthJournalService.shared.prune(retentionDays: 30, now: now, calendar: self.utc())

            let saved = try await DatabaseManager.shared.fetchJournalCheckpoints()
            XCTAssertEqual(saved.map(\.unitKey), [Self.place])
            XCTAssertEqual(saved.first?.countBytes, 100 * Self.mbDecimal)
            XCTAssertEqual(saved.first?.countStartDay, self.at(7, 0, from: base))
        }
    }

    func testPruningTwiceOnOneDayChangesNothing() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let path = self.trackedPath(trackedPathId)
            let base = self.augustFirst()
            let now = self.at(60, 20, from: base)
            for day in [5, 6, 7, 45] {
                try await self.record(path, self.at(day, 10, from: base), 300 * Self.mbDecimal)
            }

            await GrowthJournalService.shared.prune(retentionDays: 30, now: now, calendar: self.utc())
            let once = try await DatabaseManager.shared.fetchJournalCheckpoints()
            let feedOnce = try await GrowthJournalService.shared.changeFeed(
                trackedPaths: [path], now: now, calendar: self.utc()
            )
            await GrowthJournalService.shared.prune(retentionDays: 30, now: now, calendar: self.utc())
            let twice = try await DatabaseManager.shared.fetchJournalCheckpoints()
            let feedTwice = try await GrowthJournalService.shared.changeFeed(
                trackedPaths: [path], now: now, calendar: self.utc()
            )

            XCTAssertEqual(once, twice)
            XCTAssertEqual(feedOnce, feedTwice)
            XCTAssertEqual(feedOnce.episodes.first?.netBytes, 1_200 * Self.mbDecimal)
        }
    }

    func testRunAcrossTheCutoffCountsOnce() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let path = self.trackedPath(trackedPathId)
            let base = self.augustFirst()
            let now = self.at(60, 20, from: base)
            let cutoffDay = 60 - 29
            let events = [
                (self.at(cutoffDay - 1, 23, 45, from: base), 200 * Self.mbDecimal),
                (self.at(cutoffDay, 0, 15, from: base), 300 * Self.mbDecimal),
                (self.at(cutoffDay + 3, 10, from: base), 600 * Self.mbDecimal)
            ]
            for (date, net) in events {
                try await self.record(path, date, net)
            }

            await GrowthJournalService.shared.prune(retentionDays: 30, now: now, calendar: self.utc())

            let saved = try await DatabaseManager.shared.fetchJournalCheckpoints()
            XCTAssertTrue(saved.isEmpty)
            let feed = try await GrowthJournalService.shared.changeFeed(
                trackedPaths: [path], now: now, calendar: self.utc()
            )
            let full = EpisodeBuilder.build(
                slots: events.map { self.memorySlot($0.0, $0.1) }, now: now, calendar: self.utc()
            )
            XCTAssertEqual(feed.episodes.map(\.netBytes), [1_100 * Self.mbDecimal])
            XCTAssertEqual(self.rowKeys(feed), self.rowKeys(full))
        }
    }

    func testCrossingInsideARunAcrossTheCutoffStaysOnTheRunStartDay() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let path = self.trackedPath(trackedPathId)
            let base = self.augustFirst()
            let now = self.at(60, 20, from: base)
            let cutoffDay = 60 - 29
            let events = [
                (self.at(cutoffDay - 1, 23, 45, from: base), 600 * Self.mbDecimal),
                (self.at(cutoffDay, 0, 15, from: base), 500 * Self.mbDecimal)
            ]
            for (date, net) in events {
                try await self.record(path, date, net)
            }

            await GrowthJournalService.shared.prune(retentionDays: 30, now: now, calendar: self.utc())

            let feed = try await GrowthJournalService.shared.changeFeed(
                trackedPaths: [path], now: now, calendar: self.utc()
            )
            XCTAssertTrue(feed.episodes.isEmpty)
        }
    }

    func testRunHeldAtTheCutoffIsFoldedByTheNextPrune() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let path = self.trackedPath(trackedPathId)
            let base = self.augustFirst()
            let cutoffDay = 60 - 29
            try await self.record(path, self.at(cutoffDay - 1, 23, 45, from: base), 200 * Self.mbDecimal)
            try await self.record(path, self.at(cutoffDay, 0, 15, from: base), 300 * Self.mbDecimal)

            await GrowthJournalService.shared.prune(
                retentionDays: 30, now: self.at(60, 20, from: base), calendar: self.utc()
            )
            await GrowthJournalService.shared.prune(
                retentionDays: 30, now: self.at(61, 20, from: base), calendar: self.utc()
            )

            let saved = try await DatabaseManager.shared.fetchJournalCheckpoints()
            XCTAssertEqual(saved.first?.countBytes, 500 * Self.mbDecimal)
            let input = try await DatabaseManager.shared.fetchChangeFeedInput(trackedPathIds: [trackedPathId])
            XCTAssertTrue(input.slots.isEmpty)
        }
    }

    func testCheckpointsOfPlacesQuietForNinetyDaysExpire() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let path = self.trackedPath(trackedPathId)
            let base = self.utc().date(from: DateComponents(year: 2026, month: 3, day: 1))!
            let now = self.at(200, 20, from: base)
            let cutoffDay = 200 - 29
            let stale = "place|/Users/tester/stale"
            let recent = "place|/Users/tester/recent"
            try await self.record(path, self.at(cutoffDay - 91, 10, from: base), 300 * Self.mbDecimal, unit: stale)
            try await self.record(path, self.at(cutoffDay - 89, 10, from: base), 300 * Self.mbDecimal, unit: recent)
            let seeded = JournalCheckpoint(
                unitKey: "place|/Users/tester/seeded",
                asOf: base,
                countBytes: 100 * Self.mbDecimal,
                grossBytes: 100 * Self.mbDecimal,
                countStartDay: base,
                lastActiveDay: base
            )
            try await DatabaseManager.shared.replaceJournalCheckpoints([seeded])

            await GrowthJournalService.shared.prune(retentionDays: 30, now: now, calendar: self.utc())

            let saved = try await DatabaseManager.shared.fetchJournalCheckpoints()
            XCTAssertEqual(saved.map(\.unitKey), [recent])
        }
    }

    func testFeedAfterEachDaysPruneEqualsTheFullHistoryAndNeverDrifts() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let path = self.trackedPath(trackedPathId)
            let calendar = self.utc()
            let base = self.augustFirst()
            let other = "place|/Users/tester/other"
            var history: [JournalSlot] = []
            var previous: [ChangeEpisode] = []

            for day in 0..<75 {
                let when = self.at(day, 10, from: base)
                let otherNet = (day.isMultiple(of: 3) ? 400 : -150) * Self.mbDecimal
                try await self.record(path, when, 250 * Self.mbDecimal)
                try await self.record(path, when, otherNet, unit: other)
                history.append(self.memorySlot(when, 250 * Self.mbDecimal))
                history.append(self.memorySlot(when, otherNet, unit: other))
                let now = self.at(day, 20, from: base)

                await GrowthJournalService.shared.prune(retentionDays: 30, now: now, calendar: calendar)
                let feed = try await GrowthJournalService.shared.changeFeed(
                    trackedPaths: [path], now: now, calendar: calendar
                )
                let expected = EpisodeBuilder.build(slots: history, now: now, calendar: calendar)

                XCTAssertEqual(self.rowKeys(feed), self.rowKeys(expected), "day \(day)")
                XCTAssertEqual(feed.weekNetBytes, expected.weekNetBytes, "day \(day)")
                XCTAssertEqual(feed.smallerChangeCount, expected.smallerChangeCount, "day \(day)")
                XCTAssertEqual(feed.smallerChangeNetBytes, expected.smallerChangeNetBytes, "day \(day)")

                let windowStart = EpisodeBuilder.windowStart(now: now, calendar: calendar)
                for episode in previous where episode.day >= windowStart {
                    let same = feed.episodes.first { $0.id == episode.id }
                    XCTAssertEqual(same?.netBytes, episode.netBytes, "day \(day) \(episode.id)")
                    XCTAssertEqual(same?.buildingSince, episode.buildingSince, "day \(day) \(episode.id)")
                }
                previous = feed.episodes
            }
        }
    }

    func testOnePruneOverManyDaysEqualsTheFullHistoryAcrossMidnightRuns() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let path = self.trackedPath(trackedPathId)
            let calendar = self.utc()
            let base = self.augustFirst()
            let steady = "place|/Users/tester/steady"
            var history: [JournalSlot] = []

            func add(_ date: Date, _ net: Int64, unit: String = ChangeFeedStoreTests.place) async throws {
                try await self.record(path, date, net, unit: unit)
                history.append(self.memorySlot(date, net, unit: unit))
            }

            try await add(self.at(5, 10, from: base), 2_000 * Self.mbDecimal)
            try await add(self.at(5, 23, from: base), -500 * Self.mbDecimal)
            try await add(self.at(5, 23, 30, from: base), -500 * Self.mbDecimal)
            try await add(self.at(6, 0, from: base), -500 * Self.mbDecimal)
            try await add(self.at(6, 0, 30, from: base), 300 * Self.mbDecimal)
            try await add(self.at(9, 12, from: base), 100 * Self.mbDecimal)
            for day in 0..<30 {
                try await add(self.at(day, 22, 30, from: base), 70 * Self.mbDecimal, unit: steady)
                try await add(self.at(day, 23, from: base), 70 * Self.mbDecimal, unit: steady)
                try await add(self.at(day, 23, 30, from: base), 70 * Self.mbDecimal, unit: steady)
                try await add(self.at(day + 1, 0, from: base), 70 * Self.mbDecimal, unit: steady)
            }
            for day in 45..<58 {
                try await add(self.at(day, 9, from: base), 400 * Self.mbDecimal)
                try await add(self.at(day, 23, 30, from: base), 200 * Self.mbDecimal, unit: steady)
                try await add(self.at(day + 1, 0, from: base), 200 * Self.mbDecimal, unit: steady)
            }
            let now = self.at(60, 20, from: base)
            let cutoff = self.at(60 - 29, 0, from: base)

            try await DatabaseManager.shared.pruneGrowthJournalBuckets(olderThan: cutoff, calendar: calendar)

            let folded = EpisodeBuilder.foldedCounts(
                slots: history.filter { $0.firstAt < cutoff }, carries: [:], calendar: calendar
            )
            let saved = try await DatabaseManager.shared.fetchJournalCheckpoints()
            XCTAssertEqual(
                Dictionary(uniqueKeysWithValues: saved.map { ($0.unitKey, $0.state) }),
                folded.filter { $0.value.count != 0 }
            )
            XCTAssertFalse(saved.isEmpty)

            let feed = try await GrowthJournalService.shared.changeFeed(
                trackedPaths: [path], now: now, calendar: calendar
            )
            let expected = EpisodeBuilder.build(slots: history, now: now, calendar: calendar)
            XCTAssertEqual(self.rowKeys(feed), self.rowKeys(expected))
            XCTAssertEqual(feed.weekNetBytes, expected.weekNetBytes)
            XCTAssertEqual(feed.smallerChangeCount, expected.smallerChangeCount)
            XCTAssertEqual(feed.smallerChangeNetBytes, expected.smallerChangeNetBytes)
            XCTAssertFalse(expected.episodes.isEmpty)

            let remaining = try await DatabaseManager.shared.fetchChangeFeedInput(trackedPathIds: [trackedPathId])
            XCTAssertTrue(remaining.slots.allSatisfy { $0.firstAt >= cutoff })
        }
    }

    func testPlaceActiveEveryHourForFourMonthsKeepsAFewDaysOfJournalAndTheSameFeed() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let path = self.trackedPath(trackedPathId)
            let calendar = self.utc()
            let base = self.augustFirst()
            var history: [JournalSlot] = []
            var peakRows = 0

            for day in 0..<120 {
                for hour in 0..<24 {
                    let when = self.at(day, hour, from: base)
                    try await self.record(path, when, 30 * Self.mbDecimal)
                    history.append(self.memorySlot(when, 30 * Self.mbDecimal))
                }
                let now = self.at(day, 23, 30, from: base)
                await GrowthJournalService.shared.prune(retentionDays: 30, now: now, calendar: calendar)
                let input = try await DatabaseManager.shared.fetchChangeFeedInput(trackedPathIds: [trackedPathId])
                peakRows = max(peakRows, input.slots.count)

                if day % 10 == 9 {
                    let feed = try await GrowthJournalService.shared.changeFeed(
                        trackedPaths: [path], now: now, calendar: calendar
                    )
                    let expected = EpisodeBuilder.build(slots: history, now: now, calendar: calendar)
                    XCTAssertEqual(self.rowKeys(feed), self.rowKeys(expected), "day \(day)")
                    XCTAssertEqual(feed.weekNetBytes, expected.weekNetBytes, "day \(day)")
                }
            }

            XCTAssertLessThanOrEqual(peakRows, 32 * 24)
        }
    }

    // MARK: - Cost

    /// SQL read plus build over 200k buckets in the window. The number is
    /// reported, not asserted (look for "CHANGE_FEED_MEASURE" in the test log).
    func testMeasureFeedReadAndBuildOn200kBuckets() throws {
        let directory = try createTrackedPathDirectory(named: "PrunrFeedMeasure")
        defer {
            try? DatabaseManager.shared.close()
            try? FileManager.default.removeItem(at: directory)
        }
        try DatabaseManager.shared.initialize(at: directory.appendingPathComponent("prunr.sqlite").path)
        let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)

        let trackedPathIds = [UUID(), UUID()]
        let now = Date()
        let calendar = Calendar.current
        let since = EpisodeBuilder.windowStart(now: now, calendar: calendar)
        let unitCount = 2_000
        let bucketsPerUnit = 100
        let windowMinutes = max(1, Int(now.timeIntervalSince(since) / 60) - 1)

        try dbPool.write { db in
            let statement = try db.makeStatement(sql: """
                INSERT INTO growthJournalBucket
                    (trackedPathId, bucketStart, category, subcategory, deltaBytes, source, unitKey)
                VALUES (?, ?, ?, '', ?, 'watch', ?)
                """)
            for unit in 0..<unitCount {
                let unitKey = "place|/Users/tester/projects/p\(unit)"
                let trackedPathId = trackedPathIds[unit % trackedPathIds.count].uuidString
                for index in 0..<bucketsPerUnit {
                    // Spread each unit's minutes across the week, distinct per unit.
                    let minute = (unit * 7 + index * (windowMinutes / bucketsPerUnit)) % windowMinutes
                    let bucketStart = since.addingTimeInterval(TimeInterval(minute * 60))
                    // Tens of MB per bucket, a third of them shrinks: most units
                    // cross the 1 GB line once or twice in the window.
                    let delta = Int64((index % 3 == 0 ? -1 : 1) * (10 + unit % 90 + index)) * 1_000_000
                    try statement.execute(arguments: [trackedPathId, bucketStart, "developer", delta, unitKey])
                }
            }
        }
        let bucketCount = try dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM growthJournalBucket") ?? 0
        }
        XCTAssertEqual(bucketCount, unitCount * bucketsPerUnit)

        func readAndBuild() throws -> (slots: Int, rows: Int) {
            let slots = try dbPool.read { db in
                try DatabaseManager.fetchJournalSlots(db: db, trackedPathIds: trackedPathIds, since: since)
            }
            let feed = EpisodeBuilder.build(slots: slots, now: now, calendar: calendar)
            return (slots.count, feed.episodes.count)
        }

        // First run, timed per phase: the SQL read, then the pure build.
        let readStarted = Date()
        let slots = try dbPool.read { db in
            try DatabaseManager.fetchJournalSlots(db: db, trackedPathIds: trackedPathIds, since: since)
        }
        let buildStarted = Date()
        let feed = EpisodeBuilder.build(slots: slots, now: now, calendar: calendar)
        let finished = Date()
        func ms(_ from: Date, _ to: Date) -> String { String(format: "%.1f", to.timeIntervalSince(from) * 1_000) }
        let line = "CHANGE_FEED_MEASURE window_days=\(GrowthJournalService.historyWindowDays) buckets=\(bucketCount) slots=\(slots.count) rows=\(feed.episodes.count) sql_ms=\(ms(readStarted, buildStarted)) build_ms=\(ms(buildStarted, finished)) first_run_ms=\(ms(readStarted, finished))"
        // Both streams, so the line reaches the xcodebuild log whichever one
        // the runner keeps.
        print(line)
        NSLog("%@", line)
        XCTAssertGreaterThan(feed.episodes.count, 0)

        measure {
            _ = try? readAndBuild()
        }
    }
}
