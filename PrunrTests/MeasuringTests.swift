import XCTest
import GRDB
@testable import Prunr

/// Scans, watcher refreshes and the change list together, on real files: what
/// the list says must match what happened to the disk.
final class MeasuringTests: PrunrTestCase {
    /// Fixture files are multiples of this; `scale` lifts one over the 1 GB row line.
    private static let unit = 65_536
    private static let scale: Int64 = 20_000

    /// A small home folder with its tracked path.
    private final class Home: @unchecked Sendable {
        let url: URL
        let trackedPath: TrackedPath
        private let dateFile: (URL) throws -> Void
        private let files = FileManager.default
        private var ageHours = 1

        /// `dateFile` makes a written file older than the history a first scan rebuilds.
        init(url: URL, trackedPathId: UUID, dateFile: @escaping (URL) throws -> Void) {
            self.url = url
            self.dateFile = dateFile
            trackedPath = TrackedPath(id: trackedPathId, url: url, displayName: "Home")
        }

        func path(_ relative: String) -> URL {
            url.appendingPathComponent(relative)
        }

        func write(_ relative: String, units: Int) throws {
            let file = path(relative)
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0x5A, count: units * MeasuringTests.unit).write(to: file)
            try dateFile(file)
        }

        func move(_ relative: String, to target: String) throws {
            try files.createDirectory(at: path(target).deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.moveItem(at: path(relative), to: path(target))
        }

        func delete(_ relative: String) throws {
            try files.removeItem(at: path(relative))
        }

        func setReadable(_ readable: Bool, _ relative: String) throws {
            try files.setAttributes([.posixPermissions: readable ? 0o755 : 0], ofItemAtPath: path(relative).path)
        }

        @discardableResult
        func scan() async throws -> Snapshot {
            let snapshot = try await BaselineService.shared.createBaseline(trackedPath: trackedPath, ignoredNames: [])
            try await letTimePass()
            return snapshot
        }

        @discardableResult
        func watch(_ changed: String...) async throws -> RecentChangeService.RefreshResult {
            let result = await RecentChangeService.shared.refreshChangedPaths(Set(changed.map(path)), trackedPath: trackedPath)
            try await letTimePass()
            return result
        }

        /// Moves everything recorded so far into the past, each time further
        /// than the whole history before it.
        private func letTimePass() async throws {
            let shift = "-\(ageHours) hours"
            ageHours *= 2
            let format = "%Y-%m-%d %H:%M:%f"
            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            try await dbPool.write { db in
                try db.execute(sql: "UPDATE snapshot SET createdAt = strftime('\(format)', createdAt, '\(shift)')")
                try db.execute(sql: """
                    UPDATE growthJournalBucket SET
                        bucketStart = strftime('\(format)', bucketStart, '\(shift)'),
                        observedSince = strftime('\(format)', observedSince, '\(shift)')
                    """)
                try db.execute(sql: "UPDATE growthJournalDetail SET bucketStart = strftime('\(format)', bucketStart, '\(shift)')")
            }
        }

        /// The change list, with every amount in fixture units.
        func feed() async throws -> Feed {
            let slots = try await DatabaseManager.shared.fetchJournalSlots(trackedPathIds: [trackedPath.id], since: .distantPast)
            let scaled = slots.map {
                JournalSlot(
                    unitKey: $0.unitKey, category: $0.category, subcategory: $0.subcategory, source: $0.source, slot: $0.slot,
                    netBytes: $0.netBytes * MeasuringTests.scale, grossBytes: $0.grossBytes * MeasuringTests.scale,
                    firstAt: $0.firstAt, observedSince: $0.observedSince
                )
            }
            let feed = EpisodeBuilder.build(slots: scaled, now: Date(), calendar: .current, home: url.path)
            let unit = Int64(MeasuringTests.unit) * MeasuringTests.scale
            return Feed(
                week: Int(feed.weekNetBytes / unit),
                rows: feed.episodes.map {
                    "\($0.title) \($0.netBytes / unit)" + ($0.isMovedToTrash ? " moved to Trash" : "")
                }
            )
        }

        /// Everything the app thinks is in the folder, in fixture units.
        func measured() async throws -> Int {
            let totals = try await DatabaseManager.shared.fetchWorkingSetCategoryTotals(for: trackedPath.id)
            return Int(totals.reduce(Int64(0)) { $0 + $1.currentSizeBytes }) / MeasuringTests.unit
        }
    }

    private struct Feed: Equatable {
        let week: Int
        /// In alphabetical order.
        let rows: [String]

        init(week: Int, rows: [String]) {
            self.week = week
            self.rows = rows.sorted()
        }

        static let nothing = Feed(week: 0, rows: [])
    }

    private func withHome(_ body: @escaping (Home) async throws -> Void) async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let url = try self.createTrackedPathDirectory(named: "PrunrMeasuring")
            let productionHome = UnitResolver.defaultHome
            UnitResolver.defaultHome = url.path
            defer {
                UnitResolver.defaultHome = productionHome
                self.removeUnlocking(url)
            }
            try await body(Home(url: url, trackedPathId: trackedPathId, dateFile: self.dateBeforeHistory))
        }
    }

    private func removeUnlocking(_ url: URL) {
        let files = FileManager.default
        for relative in ["", "/.Trash", "/Library", "/Library/Messages", "/Library/Private"] {
            try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path + relative)
        }
        try? files.removeItem(at: url)
    }

    /// The state an older version leaves behind: a finished scan of `files`
    /// and nothing that says what it could not measure.
    private func seedOlderVersion(_ home: Home, files: [String]) async throws {
        let snapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: home.trackedPath.id)
        let snapshotId = try XCTUnwrap(snapshot.id)
        let entries = try files.map {
            ScanResult(path: home.path($0).path, sizeBytes: try self.diskUsageBytes(at: home.path($0)))
        }
        try await DatabaseManager.shared.addEntries(to: snapshotId, entries: entries)
        try await DatabaseManager.shared.rebuildWorkingSet(from: snapshotId, trackedPathId: home.trackedPath.id)
        let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
        try await dbPool.write { db in
            try db.execute(
                sql: "UPDATE snapshot SET createdAt = ? WHERE id = ?",
                arguments: [Date().addingTimeInterval(-20 * 3_600), snapshotId]
            )
        }
    }

    // MARK: - Trash

    func testMovingToTheTrashFreesNothingUntilItIsEmptied() async throws {
        try await withHome { home in
            try home.write("Movies/Trip/clip.mov", units: 2)
            try home.write("Documents/notes.txt", units: 1)
            try await home.scan()

            try home.move("Movies/Trip", to: ".Trash/Trip")
            try await home.watch("Movies/Trip", ".Trash/Trip")
            var feed = try await home.feed()
            XCTAssertEqual(feed, Feed(week: 0, rows: ["Trip · Movies -2 moved to Trash"]))
            try await home.scan()
            feed = try await home.feed()
            XCTAssertEqual(feed, Feed(week: 0, rows: ["Trip · Movies -2 moved to Trash"]), "a full scan agrees")

            try home.delete(".Trash/Trip")
            try await home.watch(".Trash/Trip", ".Trash/Trip/clip.mov")
            let emptied = Feed(week: -2, rows: ["Trip · Movies -2 moved to Trash", "Trash emptied -2"])
            feed = try await home.feed()
            XCTAssertEqual(feed, emptied)
            try await home.scan()
            feed = try await home.feed()
            XCTAssertEqual(feed, emptied, "a full scan agrees")
            let measured = try await home.measured()
            XCTAssertEqual(measured, 1)
        }
    }

    func testScansAloneFollowTheTrash() async throws {
        try await withHome { home in
            try home.write("Movies/Trip/clip.mov", units: 2)
            try home.write("Documents/notes.txt", units: 1)
            try await home.scan()
            try home.move("Movies/Trip", to: ".Trash/Trip")
            try await home.scan()
            var feed = try await home.feed()
            XCTAssertEqual(feed, Feed(week: 0, rows: ["Trip · Movies -2 moved to Trash"]))
            try home.delete(".Trash/Trip")
            try await home.scan()
            feed = try await home.feed()
            XCTAssertEqual(feed, Feed(week: -2, rows: ["Trip · Movies -2 moved to Trash", "Trash emptied -2"]))
        }
    }

    func testPuttingBackFromTheTrashIsNotEmptying() async throws {
        try await withHome { home in
            try home.write("Movies/Trip/clip.mov", units: 2)
            try home.write("Documents/notes.txt", units: 1)
            try await home.scan()
            try home.move("Movies/Trip", to: ".Trash/Trip")
            try await home.watch("Movies/Trip", ".Trash/Trip")
            try home.move(".Trash/Trip", to: "Movies/Trip")
            try await home.watch("Movies/Trip", ".Trash/Trip")

            var feed = try await home.feed()
            XCTAssertEqual(feed.week, 0)
            XCTAssertFalse(feed.rows.contains { $0.hasPrefix("Trash emptied") }, "\(feed.rows)")
            try await home.scan()
            feed = try await home.feed()
            XCTAssertEqual(feed.week, 0)
            XCTAssertFalse(feed.rows.contains { $0.hasPrefix("Trash emptied") }, "\(feed.rows)")
            let measured = try await home.measured()
            XCTAssertEqual(measured, 3)
        }
    }

    func testRenameWithAWriteThenTrashThenEmpty() async throws {
        try await withHome { home in
            try home.write("Movies/Trip/clip.mov", units: 3)
            try home.write("Documents/notes.txt", units: 1)
            try await home.scan()

            try home.move("Movies/Trip", to: "Movies/Trip 2026")
            try home.write("Movies/Trip 2026/cut.mov", units: 1)
            try await home.watch("Movies/Trip", "Movies/Trip 2026", "Movies/Trip 2026/cut.mov")
            var feed = try await home.feed()
            XCTAssertEqual(feed, Feed(week: 1, rows: ["Trip · Movies -3", "Trip 2026 · Movies 4"]))

            try home.move("Movies/Trip 2026", to: ".Trash/Trip 2026")
            try await home.watch("Movies/Trip 2026", ".Trash/Trip 2026")
            feed = try await home.feed()
            XCTAssertEqual(feed.week, 1, "the Trash holds everything")

            try home.delete(".Trash/Trip 2026")
            try await home.watch(".Trash/Trip 2026")
            try await home.scan()
            feed = try await home.feed()
            XCTAssertEqual(feed.week, -3)
            let measured = try await home.measured()
            XCTAssertEqual(measured, 1)
        }
    }

    func testAppMovedToTheTrashFromOutsideTheFolderIsNotGrowth() async throws {
        try await withHome { home in
            try home.write("Documents/notes.txt", units: 1)
            try await home.scan()
            try home.write(".Trash/Game.app/Contents/data.bin", units: 4)
            try await home.watch(".Trash/Game.app")
            var feed = try await home.feed()
            XCTAssertEqual(feed, .nothing, "nothing grew: it came from the Applications folder")
            let measured = try await home.measured()
            XCTAssertEqual(measured, 5)

            try home.delete(".Trash/Game.app")
            try await home.watch(".Trash/Game.app")
            feed = try await home.feed()
            XCTAssertEqual(feed, Feed(week: -4, rows: ["Trash emptied -4"]))
        }
    }

    // MARK: - Update from an older version

    func testUpdateDoesNotReportWhatIsAlreadyInTheTrash() async throws {
        try await withHome { home in
            try home.write("Movies/Trip/clip.mov", units: 2)
            try home.write("Documents/notes.txt", units: 1)
            try home.write(".Trash/old.iso", units: 3)
            try await self.seedOlderVersion(home, files: ["Movies/Trip/clip.mov", "Documents/notes.txt"])

            try await home.watch(".Trash", ".Trash/old.iso")
            var feed = try await home.feed()
            XCTAssertEqual(feed, .nothing, "the watcher waits for the first scan")
            try await home.scan()
            feed = try await home.feed()
            XCTAssertEqual(feed, .nothing, "the first scan books nothing")
            let measured = try await home.measured()
            XCTAssertEqual(measured, 6, "but counts the Trash")

            try home.move("Movies/Trip", to: ".Trash/Trip")
            try await home.watch("Movies/Trip", ".Trash/Trip")
            feed = try await home.feed()
            XCTAssertEqual(feed, Feed(week: 0, rows: ["Trip · Movies -2 moved to Trash"]))
            try home.delete(".Trash/Trip")
            try home.delete(".Trash/old.iso")
            try await home.watch(".Trash/Trip", ".Trash/old.iso")
            try await home.scan()
            feed = try await home.feed()
            XCTAssertEqual(feed, Feed(week: -5, rows: ["Trip · Movies -2 moved to Trash", "Trash emptied -5"]))
        }
    }

    /// Versions before November recorded moves to the Trash while watching.
    func testUpdateKeepsAMoveToTheTrashAnOlderVersionRecorded() async throws {
        try await withHome { home in
            try home.write("Movies/Trip/clip.mov", units: 2)
            try home.write("Documents/notes.txt", units: 1)
            try await self.seedOlderVersion(home, files: ["Movies/Trip/clip.mov", "Documents/notes.txt"])
            let moved = try self.diskUsageBytes(at: home.path("Movies/Trip/clip.mov"))
            try home.move("Movies/Trip", to: ".Trash/Trip")
            for (path, bytes) in [("Movies/Trip/clip.mov", -moved), (".Trash/Trip/clip.mov", moved)] {
                let file = home.path(path).path
                try await GrowthJournalService.shared.recordDeltas(
                    trackedPath: home.trackedPath,
                    deltas: [.init(
                        category: GrowthCategory.categorize(path: file),
                        subcategory: GrowthCategory.subcategorize(path: file),
                        unitKey: UnitResolver.resolve(path: file)
                    ): bytes],
                    at: Date().addingTimeInterval(-10 * 3_600)
                )
            }

            try await home.scan()
            let feed = try await home.feed()
            XCTAssertEqual(feed, Feed(week: 0, rows: ["Trip · Movies -2 moved to Trash"]))
        }
    }

    func testUpdateThenAccessDoesNotReportOldPrivateFiles() async throws {
        try await withHome { home in
            try home.write("Documents/notes.txt", units: 1)
            try home.write("Library/Messages/Attachments/a.mov", units: 4)
            try home.write("Library/Private/deep/b.bin", units: 2)
            try await self.seedOlderVersion(home, files: ["Documents/notes.txt"])

            try home.setReadable(false, "Library/Private")
            try await home.scan()
            var feed = try await home.feed()
            XCTAssertEqual(feed, .nothing, "access came with the update")

            try home.setReadable(true, "Library/Private")
            try await home.scan()
            feed = try await home.feed()
            XCTAssertEqual(feed, .nothing, "access came after the first scan of this version")
            let measured = try await home.measured()
            XCTAssertEqual(measured, 7)
        }
    }

    func testUpdateWithAccessStillReportsANewBackup() async throws {
        try await withHome { home in
            try home.write("Library/Application Support/com.apple.TCC/TCC.db", units: 1)
            try await self.seedOlderVersion(home, files: ["Library/Application Support/com.apple.TCC/TCC.db"])
            try home.write("Library/Application Support/MobileSync/Backup/a", units: 4)
            try await home.scan()
            let feed = try await home.feed()
            XCTAssertEqual(feed.week, 4)
        }
    }

    /// The older version was refused these folders; access came before the
    /// first scan of this one. The disk image was written to a moment ago.
    func testUpdateAfterAccessDoesNotReportOldDocumentsOrContainers() async throws {
        try await withHome { home in
            try home.write("Movies/clip.mov", units: 1)
            try home.write("Library/Application Support/com.apple.TCC/TCC.db", units: 1)
            try home.write("Documents/archive.zip", units: 4)
            try home.write("Library/Containers/com.docker.docker/Data/Docker.raw", units: 6)
            try self.dateBeforeHistory(home.path("Library/Containers/com.docker.docker"))
            try home.write("Library/Containers/com.known.app/Data/a.bin", units: 1)
            try self.dateBeforeHistory(home.path("Library/Containers/com.known.app"))
            try await self.seedOlderVersion(home, files: ["Movies/clip.mov", "Library/Containers/com.known.app/Data/a.bin"])
            try self.setFileDates(
                home.path("Library/Containers/com.docker.docker/Data/Docker.raw"),
                birth: Date().addingTimeInterval(-60 * 86_400),
                modified: Date()
            )

            try await home.watch("Library/Containers/com.docker.docker/Data/Docker.raw", "Documents")
            var feed = try await home.feed()
            XCTAssertEqual(feed, .nothing, "the watcher waits for the first scan")

            try home.write("Library/Containers/com.known.app/Data/b.bin", units: 2)
            try home.write("Library/Containers/com.new.app/Data/c.bin", units: 3)
            try await home.scan()
            feed = try await home.feed()
            XCTAssertEqual(feed.week, 5, "what a known and a new app wrote is growth")
            let measured = try await home.measured()
            XCTAssertEqual(measured, 18)
        }
    }

    func testUpdateDoesNotReportFoldersTheOldRulesLeftOut() async throws {
        try await withHome { home in
            try home.write("Documents/notes.txt", units: 1)
            try home.write("dev/App/.build/derivedData/Build/Products/app.bin", units: 4)
            try home.write("dev/shop/library/mail/data.bin", units: 2)
            try await self.seedOlderVersion(home, files: ["Documents/notes.txt"])

            try await home.watch("dev/App/.build/derivedData/Build/Products/app.bin", "dev/shop/library/mail")
            try await home.scan()
            var feed = try await home.feed()
            XCTAssertEqual(feed, .nothing, "they were there before the update")
            let measured = try await home.measured()
            XCTAssertEqual(measured, 7, "but count in the sizes")

            try home.write("dev/App/.build/derivedData/Build/Products/more.bin", units: 3)
            try await home.watch("dev/App/.build/derivedData/Build/Products/more.bin")
            feed = try await home.feed()
            XCTAssertEqual(feed.week, 3)
        }
    }

    // MARK: - Renamed and moved folders

    func testFolderMovedInWithAWriteInsideIsCountedWhole() async throws {
        try await withHome { home in
            try home.write("Documents/notes.txt", units: 1)
            try await home.scan()
            try home.write("Games/Big Game/data/pak0", units: 4)
            try home.write("Games/Big Game/installed.json", units: 1)
            try await home.watch("Games", "Games/Big Game", "Games/Big Game/installed.json")

            var feed = try await home.feed()
            XCTAssertEqual(feed, Feed(week: 5, rows: ["Big Game · Games 5"]))
            try await home.scan()
            feed = try await home.feed()
            XCTAssertEqual(feed, Feed(week: 5, rows: ["Big Game · Games 5"]))
        }
    }

    /// Only the changed file of a known folder is read, however big the folder is.
    func testKnownFolderIsNotReadWholeForAWriteInside() async throws {
        try await withHome { home in
            try home.write("Games/Big Game/pak0", units: 1)
            try home.write("Games/Big Game/save", units: 1)
            try await home.scan()
            try home.write("Games/Big Game/pak0", units: 9)
            try home.write("Games/Big Game/save", units: 2)
            try await home.watch("Games", "Games/Big Game", "Games/Big Game/save")
            let measured = try await home.measured()
            XCTAssertEqual(measured, 3)
        }
    }

    // MARK: - Access given and taken

    func testFolderReadForTheFirstTimeIsNotGrowth() async throws {
        // What lands in the Trash without a loss elsewhere came from outside the folder.
        for (folder, growth) in [("Library/Messages", 2), (".Trash", 0)] {
            try await withHome { home in
                try home.write("Documents/notes.txt", units: 1)
                try home.write("\(folder)/old.mov", units: 4)
                try home.setReadable(false, folder)
                try await home.scan()

                try home.setReadable(true, folder)
                try await home.watch("\(folder)/old.mov", folder)
                var feed = try await home.feed()
                XCTAssertEqual(feed, .nothing, "\(folder): the watcher waits for a scan")
                try await home.scan()
                feed = try await home.feed()
                XCTAssertEqual(feed, .nothing, folder)
                var measured = try await home.measured()
                XCTAssertEqual(measured, 5, folder)

                try home.write("\(folder)/new.mov", units: 2)
                try await home.watch("\(folder)/new.mov")
                feed = try await home.feed()
                XCTAssertEqual(feed.week, growth, "\(folder): from then on it counts")
                measured = try await home.measured()
                XCTAssertEqual(measured, 7, folder)
                try await home.scan()
                feed = try await home.feed()
                XCTAssertEqual(feed.week, growth, folder)
            }
        }
    }

    func testAccessGivenTakenAndGivenAgain() async throws {
        try await withHome { home in
            let folder = "Library/Messages"
            try home.write("Documents/notes.txt", units: 1)
            try home.write("\(folder)/old.mov", units: 4)
            try home.setReadable(false, folder)
            try await home.scan()
            try home.setReadable(true, folder)
            try await home.scan()

            try home.write("\(folder)/new.mov", units: 2)
            try home.setReadable(false, folder)
            try await home.scan()
            var feed = try await home.feed()
            XCTAssertEqual(feed, .nothing, "nothing is known while it is locked")
            var measured = try await home.measured()
            XCTAssertEqual(measured, 5, "the last known files stay")

            try home.setReadable(true, folder)
            try await home.scan()
            feed = try await home.feed()
            XCTAssertEqual(feed.week, 2, "the folder was known before, so this is growth")
            measured = try await home.measured()
            XCTAssertEqual(measured, 7)
        }
    }

    func testNeverReadFolderStaysUnknownWhileItsParentIsLocked() async throws {
        try await withHome { home in
            try home.write("Documents/notes.txt", units: 1)
            try home.write("Library/known.bin", units: 1)
            try home.write("Library/Private/old.bin", units: 4)
            try home.setReadable(false, "Library/Private")
            try await home.scan()
            try home.setReadable(true, "Library/Private")
            try home.setReadable(false, "Library")
            try await home.scan()
            try home.setReadable(true, "Library")
            try await home.scan()
            let feed = try await home.feed()
            XCTAssertEqual(feed, .nothing)
            let measured = try await home.measured()
            XCTAssertEqual(measured, 6)
        }
    }

    // MARK: - Settings text

    func testSettingsNamesWhatIsNotMeasured() {
        func text(_ path: String) -> String {
            ScanFolderName(path: path, homePath: "/Users/tester").unmeasuredPlaces
        }
        XCTAssertEqual(text("/Users/tester"), "Photos, iCloud Drive, Mail, apps, the system and other users.")
        XCTAssertEqual(text("/Users/tester/Movies"), "Photos, iCloud Drive, Mail and everything outside the Movies folder.")
        XCTAssertEqual(text("/"), "Photos, iCloud Drive, Mail and what macOS keeps private.")
    }

    func testAccessTextNamesWhatAccessOpens() {
        let home = ScanFolderName(path: "/Users/tester", homePath: "/Users/tester")
        XCTAssertEqual(home.accessReason, "So Prunr can see the Trash, Messages and Safari data.")
        XCTAssertEqual(home.accessDetail(isGranted: true, isFolderBlocked: false), "Lets Prunr see the Trash, Messages and Safari data in your home folder.")
        XCTAssertEqual(home.accessDetail(isGranted: false, isFolderBlocked: false), "Needed to see the Trash, Messages and Safari data in your home folder.")
        XCTAssertEqual(home.accessDetail(isGranted: false, isFolderBlocked: true), "Prunr cannot read your home folder.")

        let movies = ScanFolderName(path: "/Users/tester/Movies", homePath: "/Users/tester")
        XCTAssertEqual(movies.accessReason, "So Prunr can see folders macOS protects.")
        XCTAssertEqual(movies.accessDetail(isGranted: false, isFolderBlocked: false), "Needed to see folders macOS protects in the Movies folder.")
    }
}
