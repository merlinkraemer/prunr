import XCTest
import GRDB
import CoreServices
@testable import Prunr

final class PrunrSmokeTests: XCTestCase {
    private func withEmptyTemporaryDatabase(
        _ body: @escaping (_ trackedPathId: UUID) async throws -> Void
    ) async throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrunrTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

        defer {
            try? DatabaseManager.shared.close()
            try? FileManager.default.removeItem(at: tempDirectory)
        }

        let dbPath = tempDirectory.appendingPathComponent("prunr.sqlite").path
        try DatabaseManager.shared.initialize(at: dbPath)

        try await body(UUID())
    }

    private func withTemporaryDatabase(
        _ body: @escaping (_ trackedPathId: UUID, _ snapshotId: Int64) async throws -> Void
    ) async throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrunrTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

        defer {
            try? DatabaseManager.shared.close()
            try? FileManager.default.removeItem(at: tempDirectory)
        }

        let dbPath = tempDirectory.appendingPathComponent("prunr.sqlite").path
        try DatabaseManager.shared.initialize(at: dbPath)

        let trackedPathId = UUID()
        let snapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
        guard let snapshotId = snapshot.id else {
            XCTFail("snapshot id should be created")
            return
        }

        try await body(trackedPathId, snapshotId)
    }

    private func workingSetMetadataByPath() async throws -> [String: (sizeBytes: Int64, pathId: Int64)] {
        let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
        return try await dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT p.path AS path, wse.sizeBytes AS sizeBytes, wse.pathId AS pathId
                    FROM workingSetEntry wse
                    JOIN pathText p ON p.id = wse.pathId
                    """
            )

            var result: [String: (sizeBytes: Int64, pathId: Int64)] = [:]
            result.reserveCapacity(rows.count)
            for row in rows {
                let path: String = row["path"] ?? ""
                let sizeBytes: Int64 = row["sizeBytes"] ?? 0
                let pathId: Int64 = row["pathId"] ?? 0
                result[path] = (sizeBytes, pathId)
            }
            return result
        }
    }

    private func workingSetUpdatedAt(trackedPathId: UUID) async throws -> Date? {
        let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
        return try await dbPool.read { db in
            try Date.fetchOne(
                db,
                sql: "SELECT updatedAt FROM workingSetTrackedPath WHERE trackedPathId = ?",
                arguments: [trackedPathId.uuidString]
            )
        }
    }

    private func createTrackedPathDirectory(
        named prefix: String
    ) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func diskUsageBytes(at url: URL) throws -> Int64 {
        var fileStat = stat()
        XCTAssertEqual(lstat(url.path, &fileStat), 0)
        return FileScanner.diskUsageBytes(for: fileStat)
    }

    @MainActor
    private func withIsolatedTrackedPathSettings<T>(
        mainBaseURL: URL,
        _ body: () async throws -> T
    ) async throws -> T {
        let settings = SettingsStore.shared
        let originalMainBasePath = settings.mainBasePath
        let originalCustomTrackedPaths = settings.customTrackedPaths
        let originalSelectedCommonPathIDs = Set(settings.selectedCommonPaths.map(\.id))
        let originalEnabledPathIDs = Set(settings.allTrackedPaths.filter { settings.isPathEnabled($0) }.map(\.id))
        let originalHasPendingScopeChanges = settings.hasPendingScopeChanges

        defer {
            settings.setMainBasePath(URL(fileURLWithPath: originalMainBasePath, isDirectory: true))
            settings.customTrackedPaths = originalCustomTrackedPaths

            for path in settings.availableCommonPaths {
                settings.setCommonPathSelected(path, selected: originalSelectedCommonPathIDs.contains(path.id))
            }

            for path in settings.allTrackedPaths {
                settings.setPathEnabled(path, enabled: originalEnabledPathIDs.contains(path.id))
            }

            settings.hasPendingScopeChanges = originalHasPendingScopeChanges
        }

        settings.setMainBasePath(mainBaseURL)
        settings.customTrackedPaths = []

        for path in settings.availableCommonPaths {
            settings.setCommonPathSelected(path, selected: false)
        }

        for path in settings.allTrackedPaths {
            settings.setPathEnabled(path, enabled: path.id == settings.mainTrackedPath.id)
        }

        settings.hasPendingScopeChanges = false
        return try await body()
    }

    @MainActor
    func testCoveredCommonLocationDoesNotTriggerScopeReset() async throws {
        let root = try createTrackedPathDirectory(named: "PrunrScope")
        defer { try? FileManager.default.removeItem(at: root) }

        let coveredURL = root.appendingPathComponent("DerivedData", isDirectory: true)
        let covered = TrackedPath(url: coveredURL, displayName: "Covered")

        try await withIsolatedTrackedPathSettings(mainBaseURL: root) {
            let settings = SettingsStore.shared

            XCTAssertTrue(settings.isCoveredByMainScope(covered))

            settings.setCommonPathSelected(covered, selected: true)
            XCTAssertFalse(settings.hasPendingScopeChanges)
        }
    }

    @MainActor
    func testLegacyScanRulesSelectionMigratesToFolder() {
        let key = "settingsSelectedTab"
        let originalValue = UserDefaults.standard.object(forKey: key)
        defer {
            if let originalValue {
                UserDefaults.standard.set(originalValue, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        UserDefaults.standard.set(2, forKey: key)

        XCTAssertEqual(SettingsSelectionModel(devMode: false).tab, .folder)
    }

    func testDownloadsPathsCategorizeAsDownloads() {
        let downloadsPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads/archive.zip")
            .path

        XCTAssertEqual(
            GrowthCategory.categorize(path: downloadsPath),
            .downloads
        )
    }

    func testAppsAndSystemDrilldownGroupsEntriesByOwner() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        XCTAssertEqual(
            GrowthCategory.cacheApplicationKey(for: "\(home)/Library/Caches/com.apple.Safari/Cache.db"),
            "com.apple.Safari"
        )
        XCTAssertEqual(
            GrowthCategory.cacheApplicationDisplayName(for: "com.apple.Safari"),
            "Safari"
        )
        XCTAssertEqual(
            GrowthCategory.cacheApplicationDisplayName(for: "com.google.Chrome.canary"),
            "Google Chrome Canary"
        )
        XCTAssertEqual(
            GrowthCategory.cacheApplicationDisplayName(for: "com.tinyspeck.slackmacgap"),
            "Slack"
        )
        XCTAssertEqual(
            GrowthCategory.cacheApplicationDisplayName(for: "com.apple.dt.Xcode"),
            "Xcode"
        )

        try await withEmptyTemporaryDatabase { [self] trackedPathId in
            let snapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let snapshotId = try XCTUnwrap(snapshot.id)
            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [
                    ScanResult(path: "\(home)/Library/Caches/com.prunrtest.Alpha/Cache.db", sizeBytes: 300),
                    ScanResult(path: "\(home)/Library/Application Support/com.prunrtest.Alpha/Blobs/blob", sizeBytes: 100),
                    ScanResult(path: "\(home)/Library/Caches/com.prunrtest.Beta/Cache/data", sizeBytes: 200)
                ]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(from: snapshotId, trackedPathId: trackedPathId)

            let groups = await self.drilldownGroups(.cachesAndSystem, trackedPathIds: [trackedPathId])

            XCTAssertEqual(groups.map(\.displayName), ["Alpha", "Beta"])
            XCTAssertEqual(groups.map(\.totalBytes), [400, 200])
            XCTAssertEqual(groups.map(\.ownerKey), ["app:com.prunrtest.alpha", "app:com.prunrtest.beta"])
            XCTAssertEqual(groups.first?.topFiles.map(\.currentSizeBytes), [300, 100])
        }
    }

    func testCacheApplicationIconResolverMapsHelperKeysWithoutVendorAliases() {
        XCTAssertEqual(
            CacheApplicationIconResolver.bundleIdentifierCandidates(
                for: "com.microsoft.VSCode.ShipIt"
            ),
            ["com.microsoft.VSCode.ShipIt", "com.microsoft.VSCode"]
        )
        XCTAssertEqual(
            CacheApplicationIconResolver.bundleIdentifierCandidates(
                for: "com.example.App.helper"
            ),
            ["com.example.App.helper", "com.example.App"]
        )
        XCTAssertEqual(
            CacheApplicationIconResolver.bundleIdentifierCandidates(for: "com.apple.Safari.SafeBrowsing"),
            ["com.apple.Safari.SafeBrowsing", "com.apple.Safari"]
        )
        XCTAssertEqual(CacheApplicationIconResolver.bundleIdentifierCandidates(for: "Google"), ["Google"])
        XCTAssertEqual(CacheApplicationIconResolver.bundleIdentifierCandidates(for: "Steam"), ["Steam"])
    }

    func testNodeModulesPathsResolveToDeveloperNodeModules() {
        XCTAssertEqual(
            GrowthCategory.subcategorize(path: "/Users/tester/dev/app/node_modules/react/index.js"),
            .nodeModules
        )
    }

    func testColimaPathsCategorizeAsDeveloper() {
        XCTAssertEqual(
            GrowthCategory.categorize(path: "/Users/tester/.colima/_lima/_disks/colima/datadisk"),
            .developer
        )
    }

    func testColimaPathsResolveToDockerSubcategory() {
        XCTAssertEqual(
            GrowthCategory.subcategorize(path: "/Users/tester/.colima/_lima/_disks/colima/datadisk"),
            .docker
        )
    }

    func testGrowthItemFlagsBigFilesAtThreshold() {
        let downloadsPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads/archive.zip")
            .path

        let item = GrowthItem(
            path: downloadsPath,
            growthBytes: bigFileThreshold,
            currentSizeBytes: bigFileThreshold,
            percentOfParent: 1.0
        )

        XCTAssertTrue(item.isBigFile)
        XCTAssertEqual(GrowthCategory.categorize(path: item.path), .downloads)
    }

    func testCategoryAggregationMatchesRuntimeClassifier() async throws {
        try await withTemporaryDatabase { _, snapshotId in
            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [
                    ScanResult(path: "/usr/local/lib/node_modules/react/index.js", sizeBytes: 2_048),
                    ScanResult(path: "/usr/local/lib/node_modules/vue/index.js", sizeBytes: 1_024)
                ]
            )

            try await DatabaseCleanupService.shared.aggregateCategoryTotals(for: snapshotId)
            let totals = try await DatabaseManager.shared.fetchCategoryTotals(for: snapshotId)

            XCTAssertEqual(
                totals.first(where: { $0.category == .applications })?.currentSizeBytes,
                3_072
            )
            XCTAssertNil(totals.first(where: { $0.category == .developer }))
        }
    }

    func testSubcategoryBreakdownUsesFullCategoryTotals() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let entries = (1...55).map { index in
                ScanResult(
                    path: "/Users/tester/dev/app/node_modules/pkg-\(index).js",
                    sizeBytes: Int64(index * 1_000)
                )
            }

            try await DatabaseManager.shared.addEntries(to: snapshotId, entries: entries)
            try await DatabaseManager.shared.rebuildWorkingSet(from: snapshotId, trackedPathId: trackedPathId)

            let groups = await self.drilldownGroups(.developer, trackedPathIds: [trackedPathId])

            let group = try XCTUnwrap(groups.first(where: { $0.subcategory == .nodeModules }))
            XCTAssertEqual(group.fileCount, 55)
            XCTAssertEqual(group.totalBytes, entries.reduce(0) { $0 + $1.sizeBytes })
            XCTAssertEqual(group.topFiles.count, SubcategoryGroup.initialLoadLimit)
        }
    }

    @MainActor
    func testLoadMoreFilesUsesStablePagingWithoutDuplicates() async throws {
        try await withTemporaryDatabase { trackedPathId, snapshotId in
            let entries = (1...55).reversed().map { index in
                ScanResult(
                    path: "/Users/tester/dev/app/node_modules/pkg-\(String(format: "%02d", index)).js",
                    sizeBytes: 1_000
                )
            }

            try await DatabaseManager.shared.addEntries(to: snapshotId, entries: entries)
            try await DatabaseManager.shared.rebuildWorkingSet(from: snapshotId, trackedPathId: trackedPathId)

            let store = DrilldownStore()
            await store.reload(trackedPathIds: [trackedPathId])
            await store.loadFiles(for: .developer, trackedPathIds: [trackedPathId])
            let groups = store.groupsByCategory[.developer] ?? []
            let group = try XCTUnwrap(groups.first(where: { $0.subcategory == .nodeModules }))

            XCTAssertEqual(
                group.topFiles.map { URL(fileURLWithPath: $0.path).lastPathComponent },
                (1...50).map { String(format: "pkg-%02d.js", $0) }
            )

            let loadedMore = await store.loadMoreFiles(for: group, category: .developer, trackedPathIds: [trackedPathId])
            let updatedGroup = try XCTUnwrap(loadedMore)
            let additionalFiles = Array(updatedGroup.topFiles.dropFirst(group.loadedFileCount))
            XCTAssertFalse(updatedGroup.hasMoreFiles)

            XCTAssertEqual(
                additionalFiles.map { URL(fileURLWithPath: $0.path).lastPathComponent },
                (51...55).map { String(format: "pkg-%02d.js", $0) }
            )
            XCTAssertEqual(
                Set(group.topFiles.map(\.path)).intersection(Set(additionalFiles.map(\.path))).count,
                0
            )
        }
    }

    func testAggregatedInventoryMergesTotalsAcrossTrackedPaths() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let secondTrackedPathId = UUID()

            let firstSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let firstSnapshotId = try XCTUnwrap(firstSnapshot.id)
            try await DatabaseManager.shared.replaceCategorySnapshots(
                snapshotId: firstSnapshotId,
                totals: [
                    .applications: 100 * 1024 * 1024,
                    .developer: 40 * 1024 * 1024
                ]
            )

            let secondSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: secondTrackedPathId)
            let secondSnapshotId = try XCTUnwrap(secondSnapshot.id)
            try await DatabaseManager.shared.replaceCategorySnapshots(
                snapshotId: secondSnapshotId,
                totals: [
                    .applications: 25 * 1024 * 1024,
                    .downloads: 10 * 1024 * 1024
                ]
            )

            let aggregation = await BaselineService.shared.getInventoryWithTrends(
                trackedPaths: [
                    TrackedPath(id: trackedPathId, url: URL(fileURLWithPath: "/Users/tester"), displayName: "tester"),
                    TrackedPath(id: secondTrackedPathId, url: URL(fileURLWithPath: "/Applications"), displayName: "Applications")
                ]
            )

            XCTAssertEqual(
                aggregation.inventory.first(where: { $0.category == .applications })?.currentSizeBytes,
                125 * 1024 * 1024
            )
            XCTAssertEqual(
                aggregation.inventory.first(where: { $0.category == .developer })?.currentSizeBytes,
                40 * 1024 * 1024
            )
            XCTAssertEqual(
                aggregation.inventory.first(where: { $0.category == .downloads })?.currentSizeBytes,
                10 * 1024 * 1024
            )
            XCTAssertEqual(aggregation.latestSnapshotIdsByPath.count, 2)
        }
    }

    func testAggregatedSubcategoryBreakdownMergesTrackedPaths() async throws {
        try await withEmptyTemporaryDatabase { [self] trackedPathId in
            let secondTrackedPathId = UUID()

            let firstSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let firstSnapshotId = try XCTUnwrap(firstSnapshot.id)
            try await DatabaseManager.shared.addEntries(
                to: firstSnapshotId,
                entries: [
                    ScanResult(path: "/Users/tester/dev/app/node_modules/react/index.js", sizeBytes: 4_096),
                    ScanResult(path: "/Users/tester/dev/app/node_modules/vue/index.js", sizeBytes: 2_048)
                ]
            )

            let secondSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: secondTrackedPathId)
            let secondSnapshotId = try XCTUnwrap(secondSnapshot.id)
            try await DatabaseManager.shared.addEntries(
                to: secondSnapshotId,
                entries: [
                    ScanResult(path: "/Applications/MyApp.app/Contents/Resources/node_modules/pkg-a.js", sizeBytes: 1_024),
                    ScanResult(path: "/Applications/MyApp.app/Contents/Resources/node_modules/pkg-b.js", sizeBytes: 512)
                ]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(from: firstSnapshotId, trackedPathId: trackedPathId)
            try await DatabaseManager.shared.rebuildWorkingSet(from: secondSnapshotId, trackedPathId: secondTrackedPathId)

            let groups = await self.drilldownGroups(.developer, trackedPathIds: [trackedPathId, secondTrackedPathId])

            let nodeModules = try XCTUnwrap(groups.first(where: { $0.subcategory == .nodeModules }))
            XCTAssertEqual(nodeModules.fileCount, 4)
            XCTAssertEqual(nodeModules.totalBytes, 7_680)
            XCTAssertEqual(nodeModules.topFiles.count, 4)
        }
    }

    func testInventoryIgnoresHistoricalTrendFallbackWithoutRecentGrowthStory() async throws {
        try await withTemporaryDatabase { trackedPathId, initialSnapshotId in
            try await DatabaseManager.shared.replaceCategorySnapshots(
                snapshotId: initialSnapshotId,
                totals: [.developer: 100 * 1024 * 1024]
            )

            let newerSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let newerSnapshotId = try XCTUnwrap(newerSnapshot.id)
            try await DatabaseManager.shared.replaceCategorySnapshots(
                snapshotId: newerSnapshotId,
                totals: [.developer: 400 * 1024 * 1024]
            )

            let trackedPath = TrackedPath(
                id: trackedPathId,
                url: URL(fileURLWithPath: "/Users/tester/dev"),
                displayName: "dev"
            )

            let inventory = await BaselineService.shared.getInventoryWithTrends(trackedPath: trackedPath)
            let developer = try XCTUnwrap(inventory.first(where: { $0.category == .developer }))

            XCTAssertNil(developer.recentGrowthStory)
        }
    }

    func testAggregatedInventoryCombinesMultipleTrackedPaths() async throws {
        try await withEmptyTemporaryDatabase { _ in
            let downloadsPath = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Downloads/archive.zip")
                .path

            let pathAId = UUID()
            let snapshotA = try await DatabaseManager.shared.createSnapshot(trackedPathId: pathAId)
            let snapshotAId = try XCTUnwrap(snapshotA.id)
            try await DatabaseManager.shared.addEntries(
                to: snapshotAId,
                entries: [
                    ScanResult(path: "/Applications/Safari.app", sizeBytes: 200),
                    ScanResult(path: downloadsPath, sizeBytes: 50)
                ]
            )

            let pathBId = UUID()
            let snapshotB = try await DatabaseManager.shared.createSnapshot(trackedPathId: pathBId)
            let snapshotBId = try XCTUnwrap(snapshotB.id)
            try await DatabaseManager.shared.addEntries(
                to: snapshotBId,
                entries: [
                    ScanResult(path: "/Applications/Xcode.app", sizeBytes: 25),
                    ScanResult(path: "/Users/tester/dev/app/node_modules/react/index.js", sizeBytes: 75)
                ]
            )

            let result = await BaselineService.shared.getInventoryWithTrends(
                trackedPaths: [
                    TrackedPath(id: pathAId, url: URL(fileURLWithPath: "/"), displayName: "A"),
                    TrackedPath(id: pathBId, url: URL(fileURLWithPath: "/opt"), displayName: "B")
                ]
            )

            XCTAssertEqual(result.latestSnapshotIdsByPath.count, 2)
            XCTAssertEqual(
                result.inventory.first(where: { $0.category == .applications })?.currentSizeBytes,
                225
            )
            XCTAssertEqual(
                result.inventory.first(where: { $0.category == .downloads })?.currentSizeBytes,
                50
            )
            XCTAssertEqual(
                result.inventory.first(where: { $0.category == .developer })?.currentSizeBytes,
                75
            )
        }
    }

    func testAggregatedSubcategoryBreakdownCombinesMultipleTrackedPaths() async throws {
        try await withEmptyTemporaryDatabase { [self] _ in
            let pathAId = UUID()
            let snapshotA = try await DatabaseManager.shared.createSnapshot(trackedPathId: pathAId)
            let snapshotAId = try XCTUnwrap(snapshotA.id)
            try await DatabaseManager.shared.addEntries(
                to: snapshotAId,
                entries: [
                    ScanResult(path: "/Users/tester/dev/app-a/node_modules/react/index.js", sizeBytes: 100),
                    ScanResult(path: "/Users/tester/dev/app-a/node_modules/vue/index.js", sizeBytes: 200)
                ]
            )

            let pathBId = UUID()
            let snapshotB = try await DatabaseManager.shared.createSnapshot(trackedPathId: pathBId)
            let snapshotBId = try XCTUnwrap(snapshotB.id)
            try await DatabaseManager.shared.addEntries(
                to: snapshotBId,
                entries: [
                    ScanResult(path: "/Users/tester/dev/app-b/node_modules/svelte/index.js", sizeBytes: 300)
                ]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(from: snapshotAId, trackedPathId: pathAId)
            try await DatabaseManager.shared.rebuildWorkingSet(from: snapshotBId, trackedPathId: pathBId)

            let groups = await self.drilldownGroups(.developer, trackedPathIds: [pathAId, pathBId])

            let nodeModules = try XCTUnwrap(groups.first(where: { $0.subcategory == .nodeModules }))
            XCTAssertEqual(nodeModules.totalBytes, 600)
            XCTAssertEqual(nodeModules.fileCount, 3)
            XCTAssertEqual(nodeModules.topFiles.first?.path, "/Users/tester/dev/app-b/node_modules/svelte/index.js")
        }
    }

    func testInventoryWithTrendsSkipsJournalFallbackWithoutComparableBaseline() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let oldSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let oldSnapshotId = try XCTUnwrap(oldSnapshot.id)
            try await DatabaseManager.shared.addEntries(
                to: oldSnapshotId,
                entries: (0..<20).map { index in
                    ScanResult(
                        path: "/tmp/project/node_modules/old-\(index).js",
                        sizeBytes: Int64(index + 1) * 1_024
                    )
                }
            )

            let currentSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let currentSnapshotId = try XCTUnwrap(currentSnapshot.id)
            try await DatabaseManager.shared.addEntries(
                to: currentSnapshotId,
                entries: (0..<200).map { index in
                    ScanResult(
                        path: "/tmp/project/node_modules/current-\(index).js",
                        sizeBytes: Int64(index + 1) * 2_048
                    )
                }
            )

            let trackedPath = TrackedPath(
                id: trackedPathId,
                url: URL(fileURLWithPath: "/Users/tester", isDirectory: true),
                displayName: "tester"
            )

            try await GrowthJournalService.shared.recordDeltas(
                trackedPath: trackedPath,
                deltas: [
                    DatabaseManager.JournalDeltaKey(category: .developer, subcategory: .nodeModules, unitKey: "place|/Users/tester/dev"): 300 * 1024 * 1024
                ]
            )

            let comparison = try await BaselineService.shared.resolveGrowthComparisonSnapshots(
                trackedPathId: trackedPathId
            )
            XCTAssertNil(comparison?.baselineSnapshotId)

            let inventory = await BaselineService.shared.getInventoryWithTrends(trackedPath: trackedPath)
            let developer = try XCTUnwrap(inventory.first(where: { $0.category == .developer }))
            XCTAssertNil(developer.recentGrowthStory)
        }
    }

    func testResolveGrowthComparisonSnapshotsSkipsIncompleteHistory() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let oldSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let oldSnapshotId = try XCTUnwrap(oldSnapshot.id)
            try await DatabaseManager.shared.addEntries(
                to: oldSnapshotId,
                entries: (1...20).map { index in
                    ScanResult(
                        path: "/Users/tester/dev/old/file-\(index).dat",
                        sizeBytes: Int64(index)
                    )
                }
            )

            let baselineSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let baselineSnapshotId = try XCTUnwrap(baselineSnapshot.id)
            try await DatabaseManager.shared.addEntries(
                to: baselineSnapshotId,
                entries: (1...160).map { index in
                    ScanResult(
                        path: "/Users/tester/dev/baseline/file-\(index).dat",
                        sizeBytes: Int64(index)
                    )
                }
            )

            let latestSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let latestSnapshotId = try XCTUnwrap(latestSnapshot.id)
            try await DatabaseManager.shared.addEntries(
                to: latestSnapshotId,
                entries: (1...180).map { index in
                    ScanResult(
                        path: "/Users/tester/dev/latest/file-\(index).dat",
                        sizeBytes: Int64(index)
                    )
                }
            )

            let resolved = try await BaselineService.shared.resolveGrowthComparisonSnapshots(
                trackedPathId: trackedPathId
            )

            XCTAssertEqual(resolved?.currentSnapshotId, latestSnapshotId)
            XCTAssertEqual(resolved?.baselineSnapshotId, baselineSnapshotId)
        }
    }

    func testStartupCleanupDeletesAbandonedNewerSnapshot() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let completedSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let completedSnapshotId = try XCTUnwrap(completedSnapshot.id)
            let entries = (1...10).map { index in
                ScanResult(
                    path: "/Users/tester/dev/complete/file-\(index).dat",
                    sizeBytes: Int64(index)
                )
            }
            try await DatabaseManager.shared.addEntries(to: completedSnapshotId, entries: entries)
            try await DatabaseManager.shared.replaceCategorySnapshots(
                snapshotId: completedSnapshotId,
                totals: [.developer: 55]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: completedSnapshotId,
                trackedPathId: trackedPathId,
                updatedAt: completedSnapshot.createdAt
            )

            let abandonedSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let abandonedSnapshotId = try XCTUnwrap(abandonedSnapshot.id)
            try await DatabaseManager.shared.addEntries(
                to: abandonedSnapshotId,
                entries: [
                    ScanResult(path: "/Users/tester/dev/partial/file.dat", sizeBytes: 100)
                ]
            )
            try await DatabaseManager.shared.replaceCategorySnapshots(
                snapshotId: abandonedSnapshotId,
                totals: [.developer: 100]
            )

            let deleted = try await DatabaseCleanupService.shared.cleanupAbandonedSnapshots()

            XCTAssertEqual(deleted, 1)
            let snapshots = try await DatabaseManager.shared.fetchRecentSnapshots(trackedPathId: trackedPathId, limit: 10)
            XCTAssertEqual(snapshots.map(\.id), [completedSnapshotId])
            let completedEntryCount = try await DatabaseManager.shared.fetchEntryCount(for: completedSnapshotId)
            XCTAssertEqual(completedEntryCount, 10)
        }
    }

    func testCleanupKeepsCompleteSnapshotWhenWorkingSetMatchesIt() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let older = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let olderId = try XCTUnwrap(older.id)
            let newer = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let newerId = try XCTUnwrap(newer.id)
            try await DatabaseManager.shared.addEntries(
                to: newerId,
                entries: [ScanResult(path: "/Users/tester/dev/file.dat", sizeBytes: 100)]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: newerId,
                trackedPathId: trackedPathId,
                updatedAt: newer.createdAt
            )

            let deleted = try await DatabaseCleanupService.shared.cleanupAbandonedSnapshots()

            XCTAssertEqual(deleted, 0)
            let snapshots = try await DatabaseManager.shared.fetchRecentSnapshots(trackedPathId: trackedPathId, limit: 10)
            XCTAssertEqual(Set(snapshots.compactMap(\.id)), [olderId, newerId])
        }
    }

    func testRecentSnapshotsOrderByIdWhenCreatedAtIsInTheFuture() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let skewed = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let skewedId = try XCTUnwrap(skewed.id)
            let later = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let laterId = try XCTUnwrap(later.id)
            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            let future = Date().addingTimeInterval(7 * 24 * 60 * 60)
            try await dbPool.write { db in
                try db.execute(
                    sql: "UPDATE snapshot SET createdAt = ? WHERE id = ?",
                    arguments: [future, skewedId]
                )
            }

            let recent = try await DatabaseManager.shared.fetchRecentSnapshots(trackedPathId: trackedPathId, limit: 10)
            XCTAssertEqual(recent.compactMap(\.id), [laterId, skewedId])
            let all = try await DatabaseManager.shared.fetchAllSnapshots(trackedPathId: trackedPathId)
            XCTAssertEqual(all.compactMap(\.id), [laterId, skewedId])
        }
    }

    func testCleanupKeepsCompleteSnapshotsAfterClockGoesBack() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let skewed = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let skewedId = try XCTUnwrap(skewed.id)
            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            let future = Date().addingTimeInterval(7 * 24 * 60 * 60)
            try await dbPool.write { db in
                try db.execute(
                    sql: "UPDATE snapshot SET createdAt = ? WHERE id = ?",
                    arguments: [future, skewedId]
                )
            }
            try await DatabaseManager.shared.addEntries(
                to: skewedId,
                entries: [ScanResult(path: "/Users/tester/dev/file.dat", sizeBytes: 100)]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: skewedId,
                trackedPathId: trackedPathId,
                updatedAt: future
            )

            let corrected = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let correctedId = try XCTUnwrap(corrected.id)
            try await DatabaseManager.shared.addEntries(
                to: correctedId,
                entries: [ScanResult(path: "/Users/tester/dev/file.dat", sizeBytes: 200)]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: correctedId,
                trackedPathId: trackedPathId,
                updatedAt: corrected.createdAt
            )

            let deleted = try await DatabaseCleanupService.shared.cleanupAbandonedSnapshots()

            XCTAssertEqual(deleted, 0)
            let snapshots = try await DatabaseManager.shared.fetchRecentSnapshots(trackedPathId: trackedPathId, limit: 10)
            XCTAssertEqual(Set(snapshots.compactMap(\.id)), [skewedId, correctedId])
        }
    }

    func testCleanupKeepsCompleteSnapshotOfPathWithoutWorkingSet() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let snapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let snapshotId = try XCTUnwrap(snapshot.id)
            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [ScanResult(path: "/Users/tester/dev/file.dat", sizeBytes: 100)]
            )

            let deleted = try await DatabaseCleanupService.shared.cleanupAbandonedSnapshots()

            XCTAssertEqual(deleted, 0)
            let snapshots = try await DatabaseManager.shared.fetchRecentSnapshots(trackedPathId: trackedPathId, limit: 10)
            XCTAssertEqual(snapshots.map(\.id), [snapshotId])
        }
    }

    func testIncompleteSnapshotIsNeverReadableAndFreshScanningSurvivesCleanup() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let snapshot = try await DatabaseManager.shared.createSnapshot(
                trackedPathId: trackedPathId,
                lifecycle: .scanning
            )
            let snapshotId = try XCTUnwrap(snapshot.id)

            let visibleSnapshots = try await DatabaseManager.shared.fetchRecentSnapshots(
                trackedPathId: trackedPathId,
                limit: 10
            )
            XCTAssertTrue(visibleSnapshots.isEmpty)

            let deleted = try await DatabaseCleanupService.shared.cleanupAbandonedSnapshots()
            XCTAssertEqual(deleted, 0)

            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            let remaining: (id: Int64?, lifecycle: String?)? = try await dbPool.read { db in
                guard let row = try Row.fetchOne(
                    db,
                    sql: "SELECT id, lifecycle FROM snapshot WHERE id = ?",
                    arguments: [snapshotId]
                ) else {
                    return nil
                }
                return (id: row["id"], lifecycle: row["lifecycle"])
            }
            XCTAssertEqual(remaining?.id, snapshotId)
            XCTAssertEqual(remaining?.lifecycle, Snapshot.Lifecycle.scanning.rawValue)
        }
    }

    func testFreshScanningSnapshotSurvivesCleanupWithWorkingSet() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let completedSnapshot = try await DatabaseManager.shared.createSnapshot(
                trackedPathId: trackedPathId
            )
            let completedSnapshotId = try XCTUnwrap(completedSnapshot.id)
            try await DatabaseManager.shared.addEntries(
                to: completedSnapshotId,
                entries: [
                    ScanResult(path: "/Users/tester/dev/file.dat", sizeBytes: 100)
                ]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: completedSnapshotId,
                trackedPathId: trackedPathId,
                updatedAt: Date()
            )

            let scanningSnapshot = try await DatabaseManager.shared.createSnapshot(
                trackedPathId: trackedPathId,
                lifecycle: .scanning
            )
            let scanningSnapshotId = try XCTUnwrap(scanningSnapshot.id)

            let deleted = try await DatabaseCleanupService.shared.cleanupAbandonedSnapshots()
            XCTAssertEqual(deleted, 0)

            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            let remainingLifecycle = try await dbPool.read { db in
                try String.fetchOne(
                    db,
                    sql: "SELECT lifecycle FROM snapshot WHERE id = ?",
                    arguments: [scanningSnapshotId]
                )
            }
            XCTAssertEqual(remainingLifecycle, Snapshot.Lifecycle.scanning.rawValue)
        }
    }

    func testStaleScanningSnapshotIsCleanedWithoutWorkingSet() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let snapshot = try await DatabaseManager.shared.createSnapshot(
                trackedPathId: trackedPathId,
                lifecycle: .scanning
            )
            let snapshotId = try XCTUnwrap(snapshot.id)

            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            let staleDate = Date().addingTimeInterval(-(DatabaseCleanupService.abandonedScanGracePeriod + 60))
            try await dbPool.write { db in
                try db.execute(
                    sql: "UPDATE snapshot SET createdAt = ? WHERE id = ?",
                    arguments: [staleDate, snapshotId]
                )
            }

            let deleted = try await DatabaseCleanupService.shared.cleanupAbandonedSnapshots()
            XCTAssertEqual(deleted, 1)

            let remainingCount = try await dbPool.read { db in
                try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM snapshot WHERE id = ?",
                    arguments: [snapshotId]
                ) ?? -1
            }
            XCTAssertEqual(remainingCount, 0)
        }
    }

    func testMarkSnapshotCompleteThrowsWhenSnapshotVanished() async throws {
        try await withEmptyTemporaryDatabase { _ in
            do {
                try await DatabaseManager.shared.markSnapshotComplete(id: 9_999_999, entryCount: 0)
                XCTFail("Expected snapshotVanished")
            } catch let error as DatabaseManager.DatabaseError {
                guard case .snapshotVanished(9_999_999) = error else {
                    return XCTFail("Unexpected DatabaseError: \(error)")
                }
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testFileScannerContinuesOnTransientFTSErrors() {
        XCTAssertNil(FileScanner.abortError(forFTSErrno: ENOENT, path: "/tmp/gone", level: 2))
        XCTAssertNil(FileScanner.abortError(forFTSErrno: ESTALE, path: "/tmp/stale", level: 2))

        guard case .permissionDenied(let deniedPath)? = FileScanner.abortError(forFTSErrno: EACCES, path: "/tmp/denied", level: 1) else {
            return XCTFail("Expected permissionDenied for EACCES")
        }
        XCTAssertEqual(deniedPath, "/tmp/denied")

        guard case .permissionDenied? = FileScanner.abortError(forFTSErrno: EPERM, path: "/tmp/perm", level: 1) else {
            return XCTFail("Expected permissionDenied for EPERM")
        }

        guard case .traversalFailed(let failedPath)? = FileScanner.abortError(forFTSErrno: EIO, path: "/tmp/io", level: 1) else {
            return XCTFail("Expected traversalFailed for EIO")
        }
        XCTAssertEqual(failedPath, "/tmp/io")
    }

    func testFileScannerSkipsUnreadableEntriesBelowTheRoot() {
        XCTAssertTrue(FileScanner.skipsUnreadableEntry(ftsErrno: EACCES, level: 1))
        XCTAssertTrue(FileScanner.skipsUnreadableEntry(ftsErrno: EPERM, level: 3))
        XCTAssertFalse(FileScanner.skipsUnreadableEntry(ftsErrno: EACCES, level: 0))
        XCTAssertFalse(FileScanner.skipsUnreadableEntry(ftsErrno: EIO, level: 1))
    }

    func testRecentGrowthStorySumsAllDeltasSinceBaseline() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let trackedPath = TrackedPath(
                id: trackedPathId,
                url: URL(fileURLWithPath: "/Users/tester/dev"),
                displayName: "dev"
            )
            let growthBytes = Int64(300 * 1024 * 1024)
            let deltaKey = DatabaseManager.JournalDeltaKey(category: .developer, subcategory: nil, unitKey: "place|/Users/tester/dev")

            // Two buckets spread over time — and one well outside any 24h window
            // to prove growth accumulates until reset, not just for the last day.
            let firstBucket = Date().addingTimeInterval(-3 * 24 * 60 * 60)
            let secondBucket = Date().addingTimeInterval(-60)

            try await GrowthJournalService.shared.recordDeltas(
                trackedPath: trackedPath,
                deltas: [deltaKey: growthBytes],
                at: firstBucket
            )
            try await GrowthJournalService.shared.recordDeltas(
                trackedPath: trackedPath,
                deltas: [deltaKey: growthBytes],
                at: secondBucket
            )

            let stories = await GrowthJournalService.shared.recentGrowthStories(
                trackedPath: trackedPath
            )

            // Cumulative total = both buckets, regardless of age within retention.
            XCTAssertEqual(stories[.developer]?.deltaBytes, growthBytes * 2)
            let story = try XCTUnwrap(stories[.developer])
            XCTAssertLessThan(story.startedAt, story.endedAt)
        }
    }

    @MainActor
    func testComparisonSummaryUsesCurrentSnapshotTimestamp() async throws {
        try await withTemporaryDatabase { trackedPathId, initialSnapshotId in
            let entries = (0..<120).map { index in
                ScanResult(
                    path: "/Users/tester/dev/pkg-\(index).dat",
                    sizeBytes: Int64(index + 1)
                )
            }
            try await DatabaseManager.shared.addEntries(to: initialSnapshotId, entries: entries)

            let newerSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let newerSnapshotId = try XCTUnwrap(newerSnapshot.id)
            try await DatabaseManager.shared.addEntries(to: newerSnapshotId, entries: entries)
            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)

            let historicalDate = Date().addingTimeInterval(-(3 * 24 * 60 * 60))
            let currentDate = Date().addingTimeInterval(-(3 * 60 * 60))

            try await dbPool.write { db in
                try db.execute(
                    sql: "UPDATE snapshot SET createdAt = ? WHERE id = ?",
                    arguments: [historicalDate, initialSnapshotId]
                )
                try db.execute(
                    sql: "UPDATE snapshot SET createdAt = ? WHERE id = ?",
                    arguments: [currentDate, newerSnapshotId]
                )
            }

            let viewModel = MainViewModel()
            viewModel.selectedPath = TrackedPath(
                id: trackedPathId,
                url: URL(fileURLWithPath: "/Users/tester/dev"),
                displayName: "dev"
            )

            await viewModel.loadSnapshots()
            await viewModel.compareSince()

            XCTAssertEqual(
                viewModel.comparisonSummary,
                "\(viewModel.formattedSnapshotDate(currentDate)) vs \(viewModel.formattedSnapshotDate(historicalDate))"
            )
            XCTAssertFalse(viewModel.comparisonSummary?.hasPrefix("Now vs ") ?? false)
        }
    }

    func testFSEventsWatcherReportsRealFilesystemChanges() async throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrunrWatcher-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempDirectory)
        }

        let watcher = await MainActor.run {
            FSEventsWatcher(pathsToWatch: [tempDirectory], coalescingInterval: 0.1)
        }
        let expectation = expectation(description: "watcher emits changed path")

        await MainActor.run {
            watcher.setOnChange { changeBatch in
                if changeBatch.changedPaths.contains(where: { $0.path.hasPrefix(tempDirectory.path) }) {
                    XCTAssertFalse(changeBatch.requiresFullRescan)
                    expectation.fulfill()
                }
            }
        }
        await MainActor.run {
            watcher.start()
        }
        try? await Task.sleep(for: .milliseconds(250))

        let fileURL = tempDirectory.appendingPathComponent("watch.txt")
        try "hello".write(to: fileURL, atomically: true, encoding: .utf8)

        await fulfillment(of: [expectation], timeout: 5.0)
        await MainActor.run {
            watcher.stop()
        }
    }

    func testFSEventsNoiseFilterIgnoresSQLiteSidecarsInPrunrDirectory() {
        let prunrDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Prunr", isDirectory: true)
            .standardizedFileURL.path
        for suffix in ["-wal", "-shm", "-journal"] {
            XCTAssertTrue(FSEventsNoiseFilter.shouldIgnore(prunrDir + "/prunr.sqlite" + suffix))
        }
    }

    func testFSEventsNoiseFilterKeepsOtherAppsGrowth() {
        let paths = [
            "/Users/tester/Library/Application Support/Other/store.sqlite-wal",
            "/Users/tester/Library/Application Support/Other/store.sqlite-shm",
            "/Users/tester/Library/Application Support/Other/store.sqlite-journal",
            "/Users/tester/Library/WebKit/com.other.app/WebsiteData/big.db",
            "/Users/tester/Library/Metadata/CoreSpotlight/index.db",
            "/Users/tester/Downloads/download.tmp",
            "/Users/tester/Documents/draft.txt~",
        ]
        for path in paths {
            XCTAssertFalse(FSEventsNoiseFilter.shouldIgnore(path), path)
        }
        XCTAssertTrue(FSEventsNoiseFilter.shouldIgnore("/Users/tester/Documents/.DS_Store"))
    }

    func testPrunrInternalPathsCoversActiveDatabaseDirectory() async throws {
        try await withEmptyTemporaryDatabase { _ in
            guard let dbPath = DatabaseManager.shared.databasePath else {
                XCTFail("Database path should be set after initialize")
                return
            }
            let dbDir = (dbPath as NSString).deletingLastPathComponent

            XCTAssertTrue(PrunrInternalPaths.isInternalPath(dbPath))
            XCTAssertTrue(PrunrInternalPaths.isInternalPath(dbPath + "-wal"))
            XCTAssertTrue(PrunrInternalPaths.isInternalPath(dbPath + "-shm"))
            XCTAssertTrue(PrunrInternalPaths.isInternalPath((dbDir as NSString).appendingPathComponent("anything.tmp")))
            XCTAssertFalse(PrunrInternalPaths.isInternalPath("/Users/tester/dev/app/file.txt"))

            // FSEvents noise filter must drop a DB write delivered as an event.
            XCTAssertTrue(FSEventsNoiseFilter.shouldIgnore(dbPath))
            XCTAssertTrue(FSEventsNoiseFilter.shouldIgnore(dbPath + "-wal"))
        }
    }

    func testCleanupCapsSnapshotHistoryByCount() async throws {
        let previousRetention = await MainActor.run { () -> Int in
            let current = SettingsStore.shared.categoryHistoryRetentionDays
            SettingsStore.shared.categoryHistoryRetentionDays = 3650
            return current
        }
        defer {
            Task { @MainActor in
                SettingsStore.shared.categoryHistoryRetentionDays = previousRetention
            }
        }

        try await withTemporaryDatabase { trackedPathId, _ in
            let retentionCap = 500
            let totalSnapshots = retentionCap + 5
            var createdSnapshotIDs: [Int64] = []

            for index in 0..<totalSnapshots {
                let snapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
                let snapshotId = try XCTUnwrap(snapshot.id)
                createdSnapshotIDs.append(snapshotId)

                try await DatabaseManager.shared.replaceCategorySnapshots(
                    snapshotId: snapshotId,
                    totals: [.developer: Int64(index + 1)]
                )
            }

            let deletedCount = try await DatabaseCleanupService.shared.cleanupOldCategoryHistory()
            let remainingSnapshots = try await DatabaseManager.shared.fetchAllSnapshots(trackedPathId: trackedPathId)
            let remainingSnapshotIDs = remainingSnapshots.compactMap(\.id)

            XCTAssertEqual(deletedCount, 6)
            XCTAssertEqual(remainingSnapshots.count, retentionCap)
            XCTAssertEqual(Set(remainingSnapshotIDs), Set(createdSnapshotIDs.suffix(retentionCap)))

            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            let categorySnapshotIDs = try await dbPool.read { db in
                try Set(Int64.fetchAll(db, sql: "SELECT DISTINCT snapshotId FROM categorySnapshot"))
            }

            XCTAssertEqual(categorySnapshotIDs, Set(remainingSnapshotIDs))
        }
    }

    private func seedCompleteSnapshot(
        trackedPathIdText: String,
        createdAt: Date,
        entries: [ScanResult],
        withCategoryTotals: Bool = true
    ) async throws -> Int64 {
        let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
        let snapshotId = try await dbPool.write { db -> Int64 in
            try db.execute(
                sql: "INSERT INTO snapshot (trackedPathId, createdAt, lifecycle) VALUES (?, ?, 'complete')",
                arguments: [trackedPathIdText, createdAt]
            )
            return db.lastInsertedRowID
        }
        try await DatabaseManager.shared.addEntries(to: snapshotId, entries: entries)
        guard withCategoryTotals else { return snapshotId }
        let totalBytes = entries.reduce(Int64(0)) { $0 + $1.sizeBytes }
        try await DatabaseManager.shared.replaceCategorySnapshots(
            snapshotId: snapshotId,
            totals: [.developer: totalBytes]
        )
        return snapshotId
    }

    private func storedPaths() async throws -> [String] {
        let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
        return try await dbPool.read { db in
            try String.fetchAll(db, sql: "SELECT path FROM pathText ORDER BY path")
        }
    }

    private func categorySnapshotCount(snapshotId: Int64) async throws -> Int {
        let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
        return try await dbPool.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM categorySnapshot WHERE snapshotId = ?",
                arguments: [snapshotId]
            ) ?? 0
        }
    }

    func testSnapshotEntryCleanupKeepsNewestPayloadPerPathAndSnapshotRows() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let otherPathId = UUID()
            let base = Date().addingTimeInterval(-3_600)

            func entries(_ prefix: String) -> [ScanResult] {
                (0..<3).map { ScanResult(path: "/Users/tester/\(prefix)/file-\($0).bin", sizeBytes: 1_000) }
            }

            var mainIds: [Int64] = []
            for index in 0..<4 {
                mainIds.append(try await self.seedCompleteSnapshot(
                    trackedPathIdText: trackedPathId.uuidString,
                    createdAt: base.addingTimeInterval(TimeInterval(index * 60)),
                    entries: entries("main-\(index)")
                ))
            }

            var otherIds: [Int64] = []
            for index in 0..<2 {
                otherIds.append(try await self.seedCompleteSnapshot(
                    trackedPathIdText: otherPathId.uuidString,
                    createdAt: base.addingTimeInterval(TimeInterval(index * 60)),
                    entries: entries("other-\(index)")
                ))
            }

            var unassignedIds: [Int64] = []
            for index in 0..<3 {
                unassignedIds.append(try await self.seedCompleteSnapshot(
                    trackedPathIdText: "",
                    createdAt: base.addingTimeInterval(TimeInterval(index * 60)),
                    entries: entries("unassigned-\(index)")
                ))
            }

            await DatabaseCleanupService.shared.performAutoCleanup()

            var mainCounts: [Int] = []
            for snapshotId in mainIds {
                mainCounts.append(try await DatabaseManager.shared.fetchEntryCount(for: snapshotId))
            }
            XCTAssertEqual(mainCounts, [0, 0, 0, 3])

            var otherCounts: [Int] = []
            for snapshotId in otherIds {
                otherCounts.append(try await DatabaseManager.shared.fetchEntryCount(for: snapshotId))
            }
            XCTAssertEqual(otherCounts, [0, 3])

            var unassignedCounts: [Int] = []
            for snapshotId in unassignedIds {
                unassignedCounts.append(try await DatabaseManager.shared.fetchEntryCount(for: snapshotId))
            }
            XCTAssertEqual(unassignedCounts, [0, 0, 3])

            let remainingSnapshots = try await DatabaseManager.shared.fetchAllSnapshots(trackedPathId: trackedPathId)
            XCTAssertEqual(Set(remainingSnapshots.compactMap(\.id)), Set(mainIds))

            for snapshotId in mainIds + otherIds + unassignedIds {
                let categoryRows = try await self.categorySnapshotCount(snapshotId: snapshotId)
                XCTAssertEqual(categoryRows, 1, "snapshot \(snapshotId) keeps its category summary")
            }
        }
    }

    func testOrphanedPathsDeletedOnlyWhenUnreferencedByEntriesOrWorkingSet() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let base = Date().addingTimeInterval(-3_600)
            let trimmedOnly = "/Users/tester/orphans/trimmed-only.bin"
            let trimmedPrevious = "/Users/tester/orphans/trimmed-previous.bin"
            let keptNew = "/Users/tester/orphans/kept-new.bin"
            let workingSetOnly = "/Users/tester/orphans/working-set-only.bin"
            let unreferenced = "/Users/tester/orphans/unreferenced.bin"

            _ = try await self.seedCompleteSnapshot(
                trackedPathIdText: trackedPathId.uuidString,
                createdAt: base,
                entries: [ScanResult(path: trimmedOnly, sizeBytes: 100)]
            )
            _ = try await self.seedCompleteSnapshot(
                trackedPathIdText: trackedPathId.uuidString,
                createdAt: base.addingTimeInterval(60),
                entries: [ScanResult(path: trimmedPrevious, sizeBytes: 100)]
            )
            let newestId = try await self.seedCompleteSnapshot(
                trackedPathIdText: trackedPathId.uuidString,
                createdAt: base.addingTimeInterval(120),
                entries: [
                    ScanResult(path: keptNew, sizeBytes: 100),
                    ScanResult(path: workingSetOnly, sizeBytes: 100),
                    ScanResult(path: unreferenced, sizeBytes: 100)
                ]
            )

            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            let trackedPathIdText = trackedPathId.uuidString
            try await dbPool.write { db in
                for path in [workingSetOnly, unreferenced] {
                    let pathId = try XCTUnwrap(
                        DatabaseManager.pathId(path, db: db)
                    )
                    try db.execute(
                        sql: "DELETE FROM snapshotEntry WHERE snapshotId = ? AND pathId = ?",
                        arguments: [newestId, pathId]
                    )
                    if path == workingSetOnly {
                        let workingSetKey = try DatabaseManager.workingSetKey(trackedPathId: trackedPathIdText, db: db)
                        try db.execute(
                            sql: "INSERT INTO workingSetEntry (trackedPathKey, pathId, sizeBytes) VALUES (?, ?, 100)",
                            arguments: [workingSetKey, pathId]
                        )
                        try DatabaseManager.touchWorkingSet(key: workingSetKey, updatedAt: Date(), db: db)
                    }
                }
            }

            await DatabaseCleanupService.shared.performAutoCleanup()

            let remaining = Set(try await self.storedPaths())
            XCTAssertFalse(remaining.contains(trimmedPrevious))
            XCTAssertTrue(remaining.contains(keptNew))
            XCTAssertTrue(remaining.contains(workingSetOnly))
            XCTAssertFalse(remaining.contains(unreferenced))
            XCTAssertFalse(remaining.contains(trimmedOnly))
        }
    }

    func testMainViewModelFallsBackToCurrentOnlyWhenOnlyIncompleteBaselineExists() async throws {
        try await withTemporaryDatabase { trackedPathId, _ in
            let currentSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let currentSnapshotId = try XCTUnwrap(currentSnapshot.id)

            let entries = (0..<200).map { index in
                ScanResult(
                    path: "/tmp/project/file-\(index).txt",
                    sizeBytes: Int64(index + 1)
                )
            }
            try await DatabaseManager.shared.addEntries(to: currentSnapshotId, entries: entries)

            let viewModel = await MainActor.run { () -> MainViewModel in
                let model = MainViewModel()
                model.selectedPath = TrackedPath(
                    id: trackedPathId,
                    url: URL(fileURLWithPath: "/tmp/project", isDirectory: true),
                    displayName: "Project"
                )
                return model
            }

            await viewModel.loadSnapshots()
            await viewModel.compareSince()

            await MainActor.run {
                XCTAssertTrue(viewModel.currentOnlyMode)
                XCTAssertTrue(viewModel.deltas.isEmpty)
                XCTAssertEqual(viewModel.currentSnapshotEntries.count, entries.count)
                XCTAssertEqual(
                    viewModel.comparisonWarning,
                    "Recent history is incomplete. Showing the latest snapshot until another full scan is available."
                )
            }
        }
    }

    func testMainViewModelSkipsIncompleteSnapshotWhenSelectingComparisonBaseline() async throws {
        try await withTemporaryDatabase { trackedPathId, _ in
            let baselineSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let baselineSnapshotId = try XCTUnwrap(baselineSnapshot.id)

            let baselineEntries = (0..<200).map { index in
                ScanResult(
                    path: "/tmp/project/file-\(index).txt",
                    sizeBytes: Int64(index + 100)
                )
            }
            try await DatabaseManager.shared.addEntries(to: baselineSnapshotId, entries: baselineEntries)

            _ = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)

            let currentSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let currentSnapshotId = try XCTUnwrap(currentSnapshot.id)
            let currentEntries = baselineEntries.enumerated().map { index, entry in
                ScanResult(
                    path: entry.path,
                    sizeBytes: index == 0 ? entry.sizeBytes + 50 : entry.sizeBytes
                )
            }
            try await DatabaseManager.shared.addEntries(to: currentSnapshotId, entries: currentEntries)

            let viewModel = await MainActor.run { () -> MainViewModel in
                let model = MainViewModel()
                model.selectedPath = TrackedPath(
                    id: trackedPathId,
                    url: URL(fileURLWithPath: "/tmp/project", isDirectory: true),
                    displayName: "Project"
                )
                return model
            }

            await viewModel.loadSnapshots()
            await viewModel.compareSince()

            await MainActor.run {
                XCTAssertFalse(viewModel.currentOnlyMode)
                XCTAssertEqual(viewModel.deltas.count, 1)
                XCTAssertEqual(viewModel.deltas.first?.oldSizeBytes, baselineEntries[0].sizeBytes)
                XCTAssertEqual(viewModel.deltas.first?.newSizeBytes, currentEntries[0].sizeBytes)
                XCTAssertEqual(
                    viewModel.comparisonWarning,
                    "Skipped 1 incomplete snapshot in the comparison window."
                )
            }
        }
    }

    func testCompactionPreservesWorkingSetOnlyPaths() async throws {
        try await withTemporaryDatabase { trackedPathId, snapshotId in
            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [
                    ScanResult(path: "/tmp/root/original.txt", sizeBytes: 1)
                ]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId
            )

            _ = try await DatabaseManager.shared.replaceWorkingSetSubtree(
                trackedPathId: trackedPathId,
                rootPath: "/tmp/root/new-folder",
                entries: [
                    ScanResult(path: "/tmp/root/new-folder/new.txt", sizeBytes: 2)
                ]
            )

            UserDefaults.standard.set(
                Date().timeIntervalSince1970,
                forKey: "databaseLastCheckpointAt"
            )
            UserDefaults.standard.set(
                Date().timeIntervalSince1970,
                forKey: "databaseLastVacuumAt"
            )

            await DatabaseCleanupService.shared.performAutoCleanup()

            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            let workingSetPaths = try await dbPool.read { db in
                try String.fetchAll(
                    db,
                    sql: """
                        SELECT p.path
                        FROM workingSetEntry wse
                        JOIN pathText p ON p.id = wse.pathId
                        ORDER BY p.path ASC
                        """
                )
            }

            XCTAssertTrue(workingSetPaths.contains("/tmp/root/new-folder/new.txt"))
        }
    }

    func testDatabaseInitializationClearsAbandonedWorkingSetRefreshStaging() async throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrunrTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

        defer {
            try? DatabaseManager.shared.close()
            try? FileManager.default.removeItem(at: tempDirectory)
        }

        let dbPath = tempDirectory.appendingPathComponent("prunr.sqlite").path
        try DatabaseManager.shared.initialize(at: dbPath)

        try await DatabaseManager.shared.appendWorkingSetRefreshStaging(
            sessionId: "stale-session",
            entries: [
                ScanResult(path: "/tmp/root/stale.txt", sizeBytes: 42)
            ]
        )

        let rowCountBefore = try await DatabaseManager.shared.dbPool?.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM workingSetRefreshStaging") ?? 0
        }
        XCTAssertEqual(rowCountBefore, 1)

        try DatabaseManager.shared.initialize(at: dbPath)

        let rowCountAfter = try await DatabaseManager.shared.dbPool?.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM workingSetRefreshStaging") ?? 0
        }
        XCTAssertEqual(rowCountAfter, 0)
    }

    func testRecentChangeRefreshPrefersFileOverTrackedRootDirectoryEvent() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let tempDirectory = try self.createTrackedPathDirectory(named: "PrunrRecentChangeRoot")
            defer {
                try? FileManager.default.removeItem(at: tempDirectory)
            }

            let changedFileURL = tempDirectory.appendingPathComponent("changed.txt")
            let untouchedFileURL = tempDirectory.appendingPathComponent("untouched.txt")
            try Data(repeating: 0x01, count: 128).write(to: changedFileURL)
            try Data(repeating: 0x02, count: 256).write(to: untouchedFileURL)

            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [
                    ScanResult(path: changedFileURL.path, sizeBytes: 128),
                    ScanResult(path: untouchedFileURL.path, sizeBytes: 256)
                ]
            )
            let initialUpdatedAt = Date(timeIntervalSinceReferenceDate: 1_000)
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId,
                updatedAt: initialUpdatedAt
            )

            try Data(repeating: 0x03, count: 512).write(to: changedFileURL)

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")
            let result = await RecentChangeService.shared.refreshChangedPaths(
                Set([tempDirectory, changedFileURL]),
                trackedPath: trackedPath
            )

            guard case .updated = result else {
                XCTFail("recent change refresh should stay incremental when a tracked-root directory event accompanies a file change")
                return
            }

            let metadata = try await self.workingSetMetadataByPath()
            let changed = try XCTUnwrap(metadata[changedFileURL.path])
            let untouched = try XCTUnwrap(metadata[untouchedFileURL.path])
            let changedExpectedBytes = try self.diskUsageBytes(at: changedFileURL)

            XCTAssertEqual(changed.sizeBytes, changedExpectedBytes)
            let workingSetUpdatedAt = try await self.workingSetUpdatedAt(trackedPathId: trackedPathId)
            XCTAssertGreaterThan(try XCTUnwrap(workingSetUpdatedAt), initialUpdatedAt)
            XCTAssertEqual(untouched.sizeBytes, 256)
        }
    }

    func testRecentChangeRefreshUpdatesVisibleInventoryFromWorkingSet() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let tempDirectory = try self.createTrackedPathDirectory(named: "PrunrRecentChangeInventory")
            defer {
                try? FileManager.default.removeItem(at: tempDirectory)
            }

            let changedFileURL = tempDirectory.appendingPathComponent("changed.txt")
            try Data(repeating: 0x0A, count: 128).write(to: changedFileURL)

            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [ScanResult(path: changedFileURL.path, sizeBytes: 128)]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId,
                updatedAt: Date(timeIntervalSinceReferenceDate: 6_000)
            )

            try Data(repeating: 0x0B, count: 512).write(to: changedFileURL)

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")
            let result = await RecentChangeService.shared.refreshChangedPaths([changedFileURL], trackedPath: trackedPath)

            guard case .updated = result else {
                XCTFail("recent change refresh should update inventory incrementally")
                return
            }

            let inventory = await BaselineService.shared.getInventoryWithTrends(trackedPath: trackedPath)
            let expectedBytes = try self.diskUsageBytes(at: changedFileURL)
            XCTAssertEqual(inventory.first(where: { $0.category == .other })?.currentSizeBytes, expectedBytes)

            let snapshots = try await DatabaseManager.shared.fetchAllSnapshots(trackedPathId: trackedPath.id)
            XCTAssertEqual(snapshots.count, 1)
        }
    }

    func testRecentChangeRefreshIgnoresPlacesFullScansSkip() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let tempDirectory = try self.createTrackedPathDirectory(named: "PrunrRecentChangeSkipRules")
            defer {
                try? FileManager.default.removeItem(at: tempDirectory)
            }

            let keptFileURL = tempDirectory.appendingPathComponent("kept.txt")
            try Data(repeating: 0x01, count: 128).write(to: keptFileURL)
            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [ScanResult(path: keptFileURL.path, sizeBytes: 128)]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId,
                updatedAt: Date(timeIntervalSinceReferenceDate: 6_500)
            )

            let skippedDirectories = [".Trash", "Pictures/Photos Library.photoslibrary", "Library/Mail"]
            var changed = Set<URL>()
            for relative in skippedDirectories {
                let directory = tempDirectory.appendingPathComponent(relative, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let file = directory.appendingPathComponent("big.bin")
                try Data(repeating: 0x02, count: 4096).write(to: file)
                changed.insert(file)
                changed.insert(directory)
            }

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")
            let result = await RecentChangeService.shared.refreshChangedPaths(changed, trackedPath: trackedPath)

            guard case .noChanges = result else {
                XCTFail("watcher must not record places full scans skip, got \(result)")
                return
            }
        }
    }

    func testScanSkipRulesMatchFullScanSkipping() {
        let root = "/Users/test"
        let ignored = ScanSkipRules.normalizedIgnoredNames(["Node_Modules"])

        func skips(_ path: String, isDirectory: Bool = false) -> Bool {
            ScanSkipRules.shouldSkip(path: path, isDirectory: isDirectory, belowRoot: root, ignoredNames: ignored)
        }

        XCTAssertFalse(skips("/Users/test/.Trash/a.bin"))
        XCTAssertFalse(skips("/Users/test/.Trash", isDirectory: true))
        XCTAssertTrue(ScanSkipRules.skipped("/Users/test/.Trash/a.bin", inVersion: 1))
        XCTAssertFalse(ScanSkipRules.skipped("/Users/test/.Trash/a.bin", inVersion: ScanSkipRules.version))
        XCTAssertFalse(ScanSkipRules.skipped("/Users/test/Movies/a.bin", inVersion: 1))
        for path in [
            "/Users/test/dev/App/.build/derivedData/Build/a.o",
            "/Users/test/dev/shop/library/mail/a.php",
            "/Users/test/dev/library/saved application state/a.bin"
        ] {
            XCTAssertFalse(skips(path), path)
            XCTAssertTrue(ScanSkipRules.skipped(path, inVersion: 1), path)
            XCTAssertFalse(ScanSkipRules.skipped(path, inVersion: ScanSkipRules.version), path)
        }
        XCTAssertTrue(skips("/Users/test/Library/Saved Application State/com.app.savedState/a"))
        XCTAssertTrue(
            ScanSkipRules.shouldSkip(path: "/Users/other/Library/Mail/V10/a.emlx", isDirectory: false, belowRoot: "/", ignoredNames: []),
            "the Mail of every account"
        )
        XCTAssertTrue(ScanSkipRules.shouldSkip(
            path: "/System/Volumes/Data/Users/other/Library/Mail/V10/a.emlx",
            isDirectory: false,
            belowRoot: "/",
            ignoredNames: []
        ))
        XCTAssertTrue(skips("/Users/test/Pictures/Photos Library.photoslibrary/x/y.jpg"))
        XCTAssertTrue(skips("/Users/test/Library/Mail/V10/a.emlx"))
        XCTAssertTrue(skips("/Users/test/Library/Mobile Documents/com~apple~CloudDocs/a.pdf"))
        XCTAssertTrue(skips("/Users/test/code/node_modules/pkg/index.js"))
        XCTAssertFalse(skips("/Users/test/Downloads/a.zip"))
        XCTAssertFalse(skips("/Users/test/Library/Caches/a.bin"))
        XCTAssertFalse(skips("/Users/test/code/node_modules"))
        XCTAssertFalse(skips("/Users/test/Downloads", isDirectory: true))
        XCTAssertFalse(skips("/Users/test/Library/Mobile Documents/loose.pdf"))
    }

    func testWorkingSetRemovalOfMissingPathPreservesSiblingPrefixes() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let root = "/tmp/root"
            let siblingPath = "\(root)/probe-sibling/file.bin"
            let entries = [
                ScanResult(path: siblingPath, sizeBytes: 512),
                ScanResult(path: "\(root)/other/file.bin", sizeBytes: 256)
            ]

            try await DatabaseManager.shared.addEntries(to: snapshotId, entries: entries)
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId,
                updatedAt: Date(timeIntervalSinceReferenceDate: 8_000)
            )

            let deltas = try await DatabaseManager.shared.removeWorkingSetPathOrSubtree(
                trackedPathId: trackedPathId,
                rootPath: "\(root)/probe",
                updatedAt: Date(timeIntervalSinceReferenceDate: 8_100)
            )

            let metadata = try await self.workingSetMetadataByPath()
            XCTAssertTrue(deltas.isEmpty)
            XCTAssertEqual(metadata[siblingPath]?.sizeBytes, 512)
            XCTAssertEqual(metadata["\(root)/other/file.bin"]?.sizeBytes, 256)
        }
    }

    func testWorkingSetRemovalDeletesDescendantRows() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let root = "/tmp/root"
            let deletedPath = "\(root)/probe/file.bin"
            let keptPath = "\(root)/other/file.bin"
            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [
                    ScanResult(path: deletedPath, sizeBytes: 512),
                    ScanResult(path: keptPath, sizeBytes: 256)
                ]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId,
                updatedAt: Date(timeIntervalSinceReferenceDate: 8_200)
            )

            let deltas = try await DatabaseManager.shared.removeWorkingSetPathOrSubtree(
                trackedPathId: trackedPathId,
                rootPath: "\(root)/probe",
                updatedAt: Date(timeIntervalSinceReferenceDate: 8_300)
            )

            let metadata = try await self.workingSetMetadataByPath()
            XCTAssertEqual(deltas.values.reduce(0, +), -512)
            XCTAssertNil(metadata[deletedPath])
            XCTAssertEqual(metadata[keptPath]?.sizeBytes, 256)
        }
    }

    func testRecentChangeRefreshPrefersFileOverAncestorDirectoryEvent() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let tempDirectory = try self.createTrackedPathDirectory(named: "PrunrRecentChangeAncestor")
            defer {
                try? FileManager.default.removeItem(at: tempDirectory)
            }

            let directoryURL = tempDirectory.appendingPathComponent("Library", isDirectory: true)
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

            let changedFileURL = directoryURL.appendingPathComponent("changed.dat")
            let untouchedFileURL = directoryURL.appendingPathComponent("untouched.dat")
            try Data(repeating: 0x04, count: 64).write(to: changedFileURL)
            try Data(repeating: 0x05, count: 96).write(to: untouchedFileURL)

            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [
                    ScanResult(path: changedFileURL.path, sizeBytes: 64),
                    ScanResult(path: untouchedFileURL.path, sizeBytes: 96)
                ]
            )
            let initialUpdatedAt = Date(timeIntervalSinceReferenceDate: 2_000)
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId,
                updatedAt: initialUpdatedAt
            )

            try Data(repeating: 0x06, count: 160).write(to: changedFileURL)

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")
            let result = await RecentChangeService.shared.refreshChangedPaths(
                Set([directoryURL, changedFileURL]),
                trackedPath: trackedPath
            )

            guard case .updated = result else {
                XCTFail("recent change refresh should keep the file-level target when an ancestor directory event is also present")
                return
            }

            let metadata = try await self.workingSetMetadataByPath()
            let changed = try XCTUnwrap(metadata[changedFileURL.path])
            let untouched = try XCTUnwrap(metadata[untouchedFileURL.path])
            let changedExpectedBytes = try self.diskUsageBytes(at: changedFileURL)

            XCTAssertEqual(changed.sizeBytes, changedExpectedBytes)
            let workingSetUpdatedAt = try await self.workingSetUpdatedAt(trackedPathId: trackedPathId)
            XCTAssertGreaterThan(try XCTUnwrap(workingSetUpdatedAt), initialUpdatedAt)
            XCTAssertEqual(untouched.sizeBytes, 96)
        }
    }

    func testRecentChangeRefreshProcessesMoreThanTwentyFourFileTargets() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let tempDirectory = try self.createTrackedPathDirectory(named: "PrunrRecentChangeBatch")
            defer {
                try? FileManager.default.removeItem(at: tempDirectory)
            }

            let fileURLs = (0..<30).map { index in
                tempDirectory.appendingPathComponent("file-\(index).bin")
            }

            for fileURL in fileURLs {
                try Data(repeating: 0x07, count: 32).write(to: fileURL)
            }

            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: fileURLs.map { ScanResult(path: $0.path, sizeBytes: 32) }
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId,
                updatedAt: Date(timeIntervalSinceReferenceDate: 3_000)
            )

            for (index, fileURL) in fileURLs.enumerated() {
                try Data(repeating: UInt8(index), count: 64).write(to: fileURL)
            }

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")
            let result = await RecentChangeService.shared.refreshChangedPaths(Set(fileURLs), trackedPath: trackedPath)

            guard case .updated = result else {
                XCTFail("recent change refresh should stay incremental for larger file batches")
                return
            }

            let metadata = try await self.workingSetMetadataByPath()
            let expectedTotalBytes = try fileURLs.reduce(into: Int64(0)) { total, fileURL in
                total += try self.diskUsageBytes(at: fileURL)
            }
            XCTAssertEqual(metadata.count, 30)
            XCTAssertEqual(metadata.values.reduce(0) { $0 + $1.sizeBytes }, expectedTotalBytes)
        }
    }

    func testRecentChangeRefreshBurstOf190TargetsWritesExpectedRowsAndJournal() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let tempDirectory = try self.createTrackedPathDirectory(named: "PrunrRecentChangeBurst")
            defer {
                try? FileManager.default.removeItem(at: tempDirectory)
            }

            let existingURLs = (0..<180).map { tempDirectory.appendingPathComponent("existing-\($0).bin") }
            let newURLs = (0..<10).map { tempDirectory.appendingPathComponent("new-\($0).bin") }
            for fileURL in existingURLs {
                try Data(repeating: 0x01, count: 32).write(to: fileURL)
            }

            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: existingURLs.map { ScanResult(path: $0.path, sizeBytes: 32) }
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId,
                updatedAt: Date(timeIntervalSinceReferenceDate: 3_000)
            )
            let before = try await self.workingSetMetadataByPath()
            let bytesBefore = before.values.reduce(Int64(0)) { $0 + $1.sizeBytes }

            let modifiedURLs = Array(existingURLs[0..<150])
            let removedURLs = Array(existingURLs[150..<180])
            for (index, fileURL) in modifiedURLs.enumerated() {
                try Data(repeating: 0x02, count: 64 + index).write(to: fileURL)
            }
            for fileURL in removedURLs {
                try FileManager.default.removeItem(at: fileURL)
            }
            for fileURL in newURLs {
                try Data(repeating: 0x03, count: 48).write(to: fileURL)
            }

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")
            let result = await RecentChangeService.shared.refreshChangedPaths(
                Set(modifiedURLs + removedURLs + newURLs),
                trackedPath: trackedPath
            )

            guard case .updated(let deltas) = result else {
                XCTFail("burst below the target cap should stay incremental")
                return
            }

            let after = try await self.workingSetMetadataByPath()
            let expectedPaths = Set((modifiedURLs + newURLs).map(\.path))
            XCTAssertEqual(Set(after.keys), expectedPaths)
            var bytesAfter = Int64(0)
            for fileURL in modifiedURLs + newURLs {
                let expected = try self.diskUsageBytes(at: fileURL)
                XCTAssertEqual(after[fileURL.path]?.sizeBytes, expected)
                bytesAfter += expected
            }

            XCTAssertEqual(deltas.values.reduce(0, +), bytesAfter - bytesBefore)

            let buckets = try await DatabaseManager.shared.fetchGrowthJournalBuckets(trackedPathId: trackedPathId)
            XCTAssertEqual(buckets.reduce(Int64(0)) { $0 + $1.deltaBytes }, bytesAfter - bytesBefore)
        }
    }

    func testRecentChangeRefreshPromotesTrackedRootDirectoryEventToFullScan() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let tempDirectory = try self.createTrackedPathDirectory(named: "PrunrRecentChangeRootOnly")
            defer {
                try? FileManager.default.removeItem(at: tempDirectory)
            }

            let fileURL = tempDirectory.appendingPathComponent("existing.bin")
            try Data(repeating: 0x08, count: 128).write(to: fileURL)

            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [ScanResult(path: fileURL.path, sizeBytes: 128)]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId,
                updatedAt: Date(timeIntervalSinceReferenceDate: 4_000)
            )

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")
            let result = await RecentChangeService.shared.refreshChangedPaths([tempDirectory], trackedPath: trackedPath)

            guard case .needsFullScan = result else {
                XCTFail("tracked-root directory events should promote to a full scan instead of rescanning the entire root incrementally")
                return
            }

            let metadata = try await self.workingSetMetadataByPath()
            XCTAssertEqual(metadata[fileURL.path]?.sizeBytes, 128)

            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            let journalCount = try await dbPool.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM growthJournalBucket") ?? 0
            }
            XCTAssertEqual(journalCount, 0)
        }
    }

    func testRecentChangeRefreshUsesAllocatedBytesForSparseFileUpdates() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let tempDirectory = try self.createTrackedPathDirectory(named: "PrunrRecentChangeSparse")
            defer {
                try? FileManager.default.removeItem(at: tempDirectory)
            }

            let fileURL = tempDirectory.appendingPathComponent("sparse.bin")
            try Data([0x01]).write(to: fileURL)

            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [ScanResult(path: fileURL.path, sizeBytes: 1)]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId,
                updatedAt: Date(timeIntervalSinceReferenceDate: 7_000)
            )

            let handle = try FileHandle(forWritingTo: fileURL)
            try handle.seek(toOffset: 1_048_575)
            try handle.write(contentsOf: Data([0xFF]))
            try handle.close()

            var fileStat = stat()
            XCTAssertEqual(lstat(fileURL.path, &fileStat), 0)
            let expectedBytes = FileScanner.diskUsageBytes(for: fileStat)
            XCTAssertNotEqual(expectedBytes, 0)

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")
            let result = await RecentChangeService.shared.refreshChangedPaths([fileURL], trackedPath: trackedPath)

            guard case .updated = result else {
                XCTFail("recent change refresh should update sparse files incrementally")
                return
            }

            let metadata = try await self.workingSetMetadataByPath()
            XCTAssertEqual(metadata[fileURL.path]?.sizeBytes, expectedBytes)
            XCTAssertLessThanOrEqual(expectedBytes, Int64(fileStat.st_size))
        }
    }

    func testRecentChangeRefreshPromotesLargeFileBatchToFullScan() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let tempDirectory = try self.createTrackedPathDirectory(named: "PrunrRecentChangeOverflow")
            defer {
                try? FileManager.default.removeItem(at: tempDirectory)
            }

            let fileURLs = (0..<193).map { index in
                tempDirectory.appendingPathComponent("file-\(index).bin")
            }

            for fileURL in fileURLs {
                try Data(repeating: 0x09, count: 32).write(to: fileURL)
            }

            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: fileURLs.map { ScanResult(path: $0.path, sizeBytes: 32) }
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId,
                updatedAt: Date(timeIntervalSinceReferenceDate: 5_000)
            )

            for (index, fileURL) in fileURLs.enumerated() {
                try Data(repeating: UInt8(index % 255), count: 64).write(to: fileURL)
            }

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")
            let result = await RecentChangeService.shared.refreshChangedPaths(Set(fileURLs), trackedPath: trackedPath)

            guard case .needsFullScan = result else {
                XCTFail("oversized incremental file batches should promote to a full scan")
                return
            }

            let metadata = try await self.workingSetMetadataByPath()
            XCTAssertEqual(metadata.count, 193)
            XCTAssertEqual(metadata.values.reduce(0) { $0 + $1.sizeBytes }, 193 * 32)

            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            let journalCount = try await dbPool.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM growthJournalBucket") ?? 0
            }
            XCTAssertEqual(journalCount, 0)
        }
    }

    func testRecentChangeRefreshIgnoresChangesBeforeFirstSnapshot() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let tempDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("PrunrRecentChange-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: tempDirectory)
            }

            let fileURL = tempDirectory.appendingPathComponent("before-baseline.txt")
            try Data(repeating: 0xAB, count: 512).write(to: fileURL)

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")
            let result = await RecentChangeService.shared.refreshChangedPaths(
                Set([fileURL]),
                trackedPath: trackedPath
            )
            guard case .noChanges = result else {
                XCTFail("recent change refresh should be ignored before the first snapshot")
                return
            }

            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            let counts = try await dbPool.read { db in
                (
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM workingSetEntry") ?? 0,
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM growthJournalBucket") ?? 0
                )
            }

            XCTAssertEqual(counts.0, 0)
            XCTAssertEqual(counts.1, 0)
        }
    }

    func testRecentChangeRefreshUpdatesInventoryFromWorkingSetWithoutNewSnapshot() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let tempDirectory = try self.createTrackedPathDirectory(named: "PrunrRecentChangeInventory")
            defer {
                try? FileManager.default.removeItem(at: tempDirectory)
            }

            let modulesDirectory = tempDirectory
                .appendingPathComponent("app/node_modules", isDirectory: true)
            try FileManager.default.createDirectory(at: modulesDirectory, withIntermediateDirectories: true)

            let fileURL = modulesDirectory.appendingPathComponent("react.js")
            try Data(repeating: 0xAA, count: 128).write(to: fileURL)

            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [ScanResult(path: fileURL.path, sizeBytes: 128)]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId,
                updatedAt: Date(timeIntervalSinceReferenceDate: 6_000)
            )

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")
            let initialInventory = await BaselineService.shared.getInventoryWithTrends(trackedPath: trackedPath)
            XCTAssertEqual(
                initialInventory.first(where: { $0.category == .developer })?.currentSizeBytes,
                128
            )

            try Data(repeating: 0xBB, count: 512).write(to: fileURL)

            let result = await RecentChangeService.shared.refreshChangedPaths([fileURL], trackedPath: trackedPath)
            guard case .updated = result else {
                XCTFail("recent change refresh should stay incremental for a single file update")
                return
            }

            let refreshedInventory = await BaselineService.shared.getInventoryWithTrends(trackedPath: trackedPath)
            let expectedBytes = try self.diskUsageBytes(at: fileURL)
            XCTAssertEqual(
                refreshedInventory.first(where: { $0.category == .developer })?.currentSizeBytes,
                expectedBytes
            )

            let snapshots = try await DatabaseManager.shared.fetchRecentSnapshots(trackedPathId: trackedPathId, limit: 10)
            XCTAssertEqual(snapshots.count, 1)
        }
    }

    func testRecentChangeRefreshKeepsRowsOfPermissionDeniedFolder() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let tempDirectory = try self.createTrackedPathDirectory(named: "PrunrRecentChangeDenied")
            let locked = tempDirectory.appendingPathComponent("locked", isDirectory: true)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
                try? FileManager.default.removeItem(at: tempDirectory)
            }

            let securedFile = locked.appendingPathComponent("deep/secret.dat")
            let openFile = tempDirectory.appendingPathComponent("open/notes.txt")
            for (url, bytes) in [(securedFile, 4_096), (openFile, 4_096)] {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(repeating: 0x5A, count: bytes).write(to: url)
            }
            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [
                    ScanResult(path: securedFile.path, sizeBytes: 4_096),
                    ScanResult(path: openFile.path, sizeBytes: 4_096)
                ]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId,
                updatedAt: Date(timeIntervalSinceReferenceDate: 1_000)
            )

            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")
            let deniedResult = await RecentChangeService.shared.refreshChangedPaths(
                [securedFile, securedFile.deletingLastPathComponent()],
                trackedPath: trackedPath
            )
            guard case .noChanges = deniedResult else {
                XCTFail("a denied path must not be refreshed or removed")
                return
            }
            let afterDenied = try await self.workingSetMetadataByPath()
            XCTAssertEqual(afterDenied[securedFile.path]?.sizeBytes, 4_096)
        }
    }

    func testRecentChangeRefreshKeepsDeniedFoldersInsideRefreshedSubtree() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let tempDirectory = try self.createTrackedPathDirectory(named: "PrunrRecentChangeDeniedSubtree")
            let parent = tempDirectory.appendingPathComponent("parent", isDirectory: true)
            let locked = parent.appendingPathComponent("locked", isDirectory: true)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
                try? FileManager.default.removeItem(at: tempDirectory)
            }

            let securedFile = locked.appendingPathComponent("secret.dat")
            let openFile = parent.appendingPathComponent("notes.txt")
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
            try Data(repeating: 0x5A, count: 4_096).write(to: securedFile)
            try Data(repeating: 0x5A, count: 4_096).write(to: openFile)
            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [
                    ScanResult(path: securedFile.path, sizeBytes: 4_096),
                    ScanResult(path: openFile.path, sizeBytes: 4_096)
                ]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId,
                updatedAt: Date(timeIntervalSinceReferenceDate: 1_000)
            )

            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
            try Data(repeating: 0x5B, count: 8_192).write(to: openFile)

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")
            let result = await RecentChangeService.shared.refreshChangedPaths([parent], trackedPath: trackedPath)
            guard case .updated = result else {
                XCTFail("the readable part of the subtree should refresh")
                return
            }

            let openBytes = try self.diskUsageBytes(at: openFile)
            let metadata = try await self.workingSetMetadataByPath()
            XCTAssertEqual(metadata[securedFile.path]?.sizeBytes, 4_096)
            XCTAssertEqual(metadata[openFile.path]?.sizeBytes, openBytes)
            XCTAssertEqual(result.deltasTotal, openBytes - 4_096)
        }
    }

    func testRecentChangeRefreshKeepsHardLinkCountingOfFullScan() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let tempDirectory = try self.createTrackedPathDirectory(named: "PrunrRecentChangeLinks")
            defer {
                try? FileManager.default.removeItem(at: tempDirectory)
            }

            let first = tempDirectory.appendingPathComponent("store/blob.bin")
            let second = tempDirectory.appendingPathComponent("modules/blob.bin")
            let sibling = tempDirectory.appendingPathComponent("modules/other.txt")
            for url in [first, second, sibling] {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            try Data(repeating: 0x01, count: 16_384).write(to: first)
            try FileManager.default.linkItem(at: first, to: second)
            try Data(repeating: 0x02, count: 4_096).write(to: sibling)

            let fullBytes = try self.diskUsageBytes(at: first)
            let siblingBytes = try self.diskUsageBytes(at: sibling)
            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [
                    ScanResult(path: first.path, sizeBytes: fullBytes),
                    ScanResult(path: second.path, sizeBytes: 0),
                    ScanResult(path: sibling.path, sizeBytes: siblingBytes)
                ]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId,
                updatedAt: Date(timeIntervalSinceReferenceDate: 1_000)
            )

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")

            let fileResult = await RecentChangeService.shared.refreshChangedPaths([second, first], trackedPath: trackedPath)
            XCTAssertEqual(fileResult.deltasTotal, 0, "touching either link of an unchanged file is not growth")
            var metadata = try await self.workingSetMetadataByPath()
            XCTAssertEqual(metadata[first.path]?.sizeBytes, fullBytes)
            XCTAssertEqual(metadata[second.path]?.sizeBytes, 0)

            try Data(repeating: 0x03, count: 4_096).write(to: sibling)
            let subtreeResult = await RecentChangeService.shared.refreshChangedPaths(
                [tempDirectory.appendingPathComponent("modules")],
                trackedPath: trackedPath
            )
            XCTAssertEqual(subtreeResult.deltasTotal, 0, "a subtree refresh must not count the second link in full")
            metadata = try await self.workingSetMetadataByPath()
            XCTAssertEqual(metadata[first.path]?.sizeBytes, fullBytes)
            XCTAssertEqual(metadata[second.path]?.sizeBytes, 0)

            try Data(repeating: 0x04, count: 32_768).write(to: first)
            let grownBytes = try self.diskUsageBytes(at: first)
            let grownResult = await RecentChangeService.shared.refreshChangedPaths([first], trackedPath: trackedPath)
            XCTAssertEqual(grownResult.deltasTotal, grownBytes - fullBytes)
            metadata = try await self.workingSetMetadataByPath()
            XCTAssertEqual(metadata[first.path]?.sizeBytes, grownBytes)
            XCTAssertEqual(metadata[second.path]?.sizeBytes, 0)
        }
    }

    func testLinkedFileBytesFollowsExistingWorkingSetRow() {
        XCTAssertEqual(FileScanner.linkedFileBytes(linkedDiskBytes: 8_192, existingBytes: 4_096), 8_192)
        XCTAssertEqual(FileScanner.linkedFileBytes(linkedDiskBytes: 8_192, existingBytes: 0), 0)
        XCTAssertEqual(FileScanner.linkedFileBytes(linkedDiskBytes: 8_192, existingBytes: nil), 0)
    }

    @MainActor
    func testIncompleteInventoryRefreshPreservesDrillDownSelection() async throws {
        let trackedRoot = try createTrackedPathDirectory(named: "PrunrIncompleteInventoryRefresh")
        defer {
            try? FileManager.default.removeItem(at: trackedRoot)
        }

        try await withEmptyTemporaryDatabase { _ in
            try await self.withIsolatedTrackedPathSettings(mainBaseURL: trackedRoot) {
                let trackedPath = SettingsStore.shared.mainTrackedPath
                let snapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPath.id)
                let snapshotId = try XCTUnwrap(snapshot.id)
                try await DatabaseManager.shared.addEntries(
                    to: snapshotId,
                    entries: [
                        ScanResult(
                            path: trackedRoot.appendingPathComponent("project/node_modules/pkg/index.js").path,
                            sizeBytes: 128
                        )
                    ]
                )
                try await DatabaseManager.shared.rebuildWorkingSet(
                    from: snapshotId,
                    trackedPathId: trackedPath.id
                )

                let manager = MenuBarManager()
                await manager.loadInventoryFromLatestSnapshot(refreshedAt: Date())
                let selectedCategory = try XCTUnwrap(
                    manager.allCategories.first(where: { $0.category == .developer })
                )
                manager.selectedInventoryCategory = selectedCategory
                manager.isDrilledDown = true

                try DatabaseManager.shared.close()
                await manager.loadInventoryFromLatestSnapshot(refreshedAt: Date())

                XCTAssertTrue(manager.isDrilledDown)
                XCTAssertEqual(manager.selectedInventoryCategory?.category, .developer)
                XCTAssertEqual(manager.allCategories.first(where: { $0.category == .developer })?.currentSizeBytes, 128)
            }
        }
    }

    func testRecentChangeRefreshAddsNewCategoryToInventoryFromWorkingSet() async throws {
        try await withTemporaryDatabase { [self] trackedPathId, snapshotId in
            let tempDirectory = try self.createTrackedPathDirectory(named: "PrunrRecentChangeNewCategory")
            defer {
                try? FileManager.default.removeItem(at: tempDirectory)
            }

            let existingFileURL = tempDirectory.appendingPathComponent("existing.txt")
            try Data(repeating: 0xCC, count: 64).write(to: existingFileURL)

            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [ScanResult(path: existingFileURL.path, sizeBytes: 64)]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: snapshotId,
                trackedPathId: trackedPathId,
                updatedAt: Date(timeIntervalSinceReferenceDate: 7_000)
            )

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")
            let initialInventory = await BaselineService.shared.getInventoryWithTrends(trackedPath: trackedPath)
            XCTAssertEqual(initialInventory.first(where: { $0.category == .developer })?.currentSizeBytes, nil)
            XCTAssertEqual(
                initialInventory.first(where: { $0.category == .other })?.currentSizeBytes,
                64
            )

            let modulesDirectory = tempDirectory
                .appendingPathComponent("app/node_modules", isDirectory: true)
            try FileManager.default.createDirectory(at: modulesDirectory, withIntermediateDirectories: true)

            let newFileURL = modulesDirectory.appendingPathComponent("pkg.js")
            try Data(repeating: 0xDD, count: 256).write(to: newFileURL)

            let result = await RecentChangeService.shared.refreshChangedPaths(
                Set([newFileURL]),
                trackedPath: trackedPath
            )
            guard case .updated = result else {
                XCTFail("recent change refresh should add a newly created file incrementally")
                return
            }

            let refreshedInventory = await BaselineService.shared.getInventoryWithTrends(trackedPath: trackedPath)
            XCTAssertEqual(
                refreshedInventory.first(where: { $0.category == .other })?.currentSizeBytes,
                64
            )
            let expectedBytes = try self.diskUsageBytes(at: newFileURL)
            XCTAssertEqual(
                refreshedInventory.first(where: { $0.category == .developer })?.currentSizeBytes,
                expectedBytes
            )
        }
    }

    func testFirstBaselineClearsStaleRealtimeGrowthState() async throws {
        try await withEmptyTemporaryDatabase { [self] trackedPathId in
            let tempDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("PrunrBaseline-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: tempDirectory)
            }

            let fileURL = tempDirectory.appendingPathComponent("existing.txt")
            try Data(repeating: 0xCD, count: 2_048).write(to: fileURL)
            try self.dateBeforeHistory(fileURL)

            _ = try await DatabaseManager.shared.replaceWorkingSetSubtree(
                trackedPathId: trackedPathId,
                rootPath: tempDirectory.path,
                entries: [ScanResult(path: fileURL.path, sizeBytes: 2_048)]
            )

            try await DatabaseManager.shared.upsertGrowthJournalBuckets(
                trackedPathId: trackedPathId,
                bucketStart: Date(),
                deltas: [
                    DatabaseManager.JournalDeltaKey(category: .other, subcategory: nil, unitKey: "place|/Users/tester/dev"): 2_048
                ]
            )

            let trackedPath = TrackedPath(id: trackedPathId, url: tempDirectory, displayName: "Temp")
            _ = try await BaselineService.shared.createBaseline(trackedPath: trackedPath)

            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            let journalCount = try await dbPool.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM growthJournalBucket") ?? 0
            }
            XCTAssertEqual(journalCount, 0)

            try await self.assertDrilldownIndexExact(trackedPathId, "after a full scan")
        }
    }

    func testScanScopeAccessAllowsReachableTemporaryDirectory() async throws {
        let directory = try createTrackedPathDirectory(named: "PrunrAccess")
        defer {
            try? FileManager.default.removeItem(at: directory)
        }

        let report = await MainActor.run {
            PermissionsService.shared.evaluateScanScopeAccess(scanRootURLs: [directory])
        }

        XCTAssertTrue(report.isGranted)
        XCTAssertTrue(report.blockedLocations.isEmpty)
    }

    func testScanScopeAccessAsyncAllowsReachableTemporaryDirectory() async throws {
        let directory = try createTrackedPathDirectory(named: "PrunrAccessAsync")
        defer {
            try? FileManager.default.removeItem(at: directory)
        }

        let report = await PermissionsService.shared.evaluateScanScopeAccessAsync(scanRootURLs: [directory])

        XCTAssertTrue(report.isGranted)
        XCTAssertTrue(report.blockedLocations.isEmpty)
    }

    @MainActor
    func testMenuBarManagerAggregatesPartialScanCategoryTotalsAcrossTrackedPaths() {
        let manager = MenuBarManager()
        let firstPath = TrackedPath(
            id: UUID(),
            url: URL(fileURLWithPath: "/tmp/prunr-path-one", isDirectory: true),
            displayName: "One"
        )
        let secondPath = TrackedPath(
            id: UUID(),
            url: URL(fileURLWithPath: "/tmp/prunr-path-two", isDirectory: true),
            displayName: "Two"
        )

        manager.applyPartialCategoryTotals(
            from: firstPath,
            totals: [.downloads: 100, .developer: 20]
        )
        manager.applyPartialCategoryTotals(
            from: secondPath,
            totals: [.downloads: 50, .developer: 5]
        )

        XCTAssertEqual(
            manager.sortedCategories.first(where: { $0.category == .downloads })?.currentSizeBytes,
            150
        )
        XCTAssertEqual(
            manager.sortedCategories.first(where: { $0.category == .developer })?.currentSizeBytes,
            25
        )
    }

    @MainActor
    func testMenuBarManagerRecentChangeRefreshUsesLiveSubcategoryStructureForAffectedCategory() async throws {
        let trackedRoot = try createTrackedPathDirectory(named: "PrunrIssue6")
        defer {
            try? FileManager.default.removeItem(at: trackedRoot)
        }

        try await withEmptyTemporaryDatabase { _ in
            try await self.withIsolatedTrackedPathSettings(mainBaseURL: trackedRoot) {
                let trackedPath = SettingsStore.shared.mainTrackedPath
                let manager = MenuBarManager()
                manager.isPopoverShown = true

                let snapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPath.id)
                let snapshotId = try XCTUnwrap(snapshot.id)
                try await DatabaseManager.shared.addEntries(
                    to: snapshotId,
                    entries: [
                        ScanResult(
                            path: trackedRoot.appendingPathComponent("app/.build/output.bin").path,
                            sizeBytes: 128_000
                        )
                    ]
                )
                try await DatabaseManager.shared.rebuildWorkingSet(
                    from: snapshotId,
                    trackedPathId: trackedPath.id
                )

                await manager.loadInventoryFromLatestSnapshot(refreshedAt: Date())

                let liveFile = trackedRoot.appendingPathComponent("app/node_modules/react/index.js")
                try FileManager.default.createDirectory(
                    at: liveFile.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let liveGrowthBytes = 2 * 1_024 * 1_024
                try Data(repeating: 0x41, count: liveGrowthBytes).write(to: liveFile)

                manager.recordFileWatcherChangeBatch(
                    FSEventsWatcher.ChangeBatch(
                        changedPaths: [liveFile],
                        requiresFullRescan: false
                    )
                )
                await manager.performRecentChangeRefresh(allowFullRefresh: false)

                XCTAssertNotNil(manager.lastDetectedChangeAt)
                XCTAssertEqual(
                    manager.sortedCategories.first(where: { $0.category == .developer })?.currentSizeBytes,
                    Int64(128_000 + liveGrowthBytes)
                )

                let refreshedInventory = await BaselineService.shared.getInventoryWithTrends(trackedPath: trackedPath)
                XCTAssertEqual(
                    refreshedInventory.first(where: { $0.category == .developer })?.currentSizeBytes,
                    Int64(128_000 + liveGrowthBytes)
                )

                let groups = await manager.loadSubcategoryBreakdown(for: .developer)
                let nodeModules = try XCTUnwrap(groups.first(where: { $0.subcategory == .nodeModules }))
                XCTAssertEqual(nodeModules.totalBytes, Int64(liveGrowthBytes))
                XCTAssertEqual(nodeModules.topFiles.first?.path, liveFile.path)
                try await self.assertDrilldownIndexExact(trackedPath.id, "after a watcher refresh")
            }
        }
    }

    @MainActor
    func testMenuBarManagerRetainsPendingRefreshWhenWatcherRequiresFullRescan() async {
        let manager = MenuBarManager()

        manager.recordFileWatcherChangeBatch(
            FSEventsWatcher.ChangeBatch(changedPaths: [], requiresFullRescan: true)
        )
        XCTAssertTrue(manager.hasPendingRecentChanges)

        await manager.performRecentChangeRefresh(allowFullRefresh: false)

        XCTAssertTrue(manager.hasPendingRecentChanges)
        XCTAssertEqual(manager.lastScheduledRecentChangeRefreshDelay, 15)
    }

    @MainActor
    func testMenuBarManagerSettlesSustainedNormalWatcherBatchesWithoutRescheduling() async throws {
        let isolatedRoot = try createTrackedPathDirectory(named: "PrunrWatcherDebounce")
        defer {
            try? FileManager.default.removeItem(at: isolatedRoot)
        }

        try await withIsolatedTrackedPathSettings(mainBaseURL: isolatedRoot) {
            let settings = SettingsStore.shared
            settings.setPathEnabled(settings.mainTrackedPath, enabled: false)
            XCTAssertTrue(settings.enabledTrackedPaths.isEmpty)

            let manager = MenuBarManager()
            let changedURL = isolatedRoot.appendingPathComponent("changed-file")
            let batch = FSEventsWatcher.ChangeBatch(
                changedPaths: [changedURL],
                requiresFullRescan: false
            )

            manager.recordFileWatcherChangeBatch(batch)
            let firstGeneration = manager.recentChangeTaskGeneration
            XCTAssertGreaterThan(firstGeneration, 0)

            for _ in 0..<1_000 {
                manager.recordFileWatcherChangeBatch(batch)
            }

            // Normal batches must retain the first debounce deadline rather than
            // moving it indefinitely under sustained filesystem activity.
            XCTAssertEqual(manager.recentChangeTaskGeneration, firstGeneration)
            XCTAssertEqual(manager.recentChangeRefreshScheduleCount, 1)
            XCTAssertEqual(manager.recentChangeRefreshRescheduleCount, 0)

            try await Task.sleep(for: .seconds(2))

            XCTAssertEqual(manager.recentChangeRefreshExecutionCount, 1)
            XCTAssertFalse(manager.hasPendingRecentChanges)
        }
    }

    @MainActor
    func testMenuBarManagerRetainsDirtyFullRefreshInsideConfiguredInterval() async throws {
        let trackedRoot = try createTrackedPathDirectory(named: "PrunrDirtyCooldown")
        defer {
            try? FileManager.default.removeItem(at: trackedRoot)
        }

        try await withEmptyTemporaryDatabase { _ in
            try await self.withIsolatedTrackedPathSettings(mainBaseURL: trackedRoot) {
                let trackedPath = SettingsStore.shared.mainTrackedPath
                let snapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPath.id)
                let snapshotId = try XCTUnwrap(snapshot.id)
                try await DatabaseManager.shared.addEntries(
                    to: snapshotId,
                    entries: [
                        ScanResult(
                            path: trackedRoot.appendingPathComponent("existing.bin").path,
                            sizeBytes: 1_000_000
                        )
                    ]
                )
                try await DatabaseManager.shared.rebuildWorkingSet(
                    from: snapshotId,
                    trackedPathId: trackedPath.id,
                    updatedAt: snapshot.createdAt
                )

                let manager = MenuBarManager()
                await manager.checkBaseline()

                manager.recordFileWatcherChangeBatch(
                    FSEventsWatcher.ChangeBatch(
                        changedPaths: [],
                        requiresFullRescan: false,
                        dirtyReason: "stream-dropped",
                        rawEventCount: 1
                    )
                )
                XCTAssertTrue(manager.hasPendingRecentChanges)
                XCTAssertEqual(manager.pendingDirtyReason, "stream-dropped")
                XCTAssertTrue(manager.needsAuthoritativeReconciliation)
            }
        }
    }

    @MainActor
    func testMenuBarManagerArmsWatcherWhenProtectedProbeIsBlockedAfterBaseline() async throws {
        let trackedRoot = try createTrackedPathDirectory(named: "PrunrWatcherAfterBaseline")
        defer {
            try? FileManager.default.removeItem(at: trackedRoot)
        }

        try await withEmptyTemporaryDatabase { _ in
            try await self.withIsolatedTrackedPathSettings(mainBaseURL: trackedRoot) {
                let trackedPath = SettingsStore.shared.mainTrackedPath
                let snapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPath.id)
                let snapshotId = try XCTUnwrap(snapshot.id)
                try await DatabaseManager.shared.addEntries(
                    to: snapshotId,
                    entries: [
                        ScanResult(
                            path: trackedRoot.appendingPathComponent("existing.bin").path,
                            sizeBytes: 1_000_000
                        )
                    ]
                )
                try await DatabaseManager.shared.rebuildWorkingSet(
                    from: snapshotId,
                    trackedPathId: trackedPath.id,
                    updatedAt: snapshot.createdAt
                )

                let manager = MenuBarManager()
                manager.isPermissionConfirmedForProtectedTraversal = false
                await manager.checkBaseline()

                XCTAssertEqual(manager.watchedPaths, [trackedRoot.standardizedFileURL.path])
            }
        }
    }

    @MainActor
    func testMenuBarManagerDirtyRootBackoffIncreasesToCap() {
        let manager = MenuBarManager()

        manager.recordFileWatcherChangeBatch(
            FSEventsWatcher.ChangeBatch(
                changedPaths: [],
                requiresFullRescan: false,
                dirtyReason: "directory-heavy",
                rawEventCount: 300
            )
        )
        XCTAssertEqual(manager.lastScheduledRecentChangeRefreshDelay, 15)

        manager.notifyDirtyRefreshCycleCompleted(stillDirty: true)
        XCTAssertEqual(manager.lastScheduledRecentChangeRefreshDelay, 30)

        for _ in 0..<10 {
            manager.notifyDirtyRefreshCycleCompleted(stillDirty: true)
        }
        XCTAssertEqual(manager.lastScheduledRecentChangeRefreshDelay, 30 * 60)
    }

    @MainActor
    func testFirstScanFailureKeepsOnboardingBaselineState() async throws {
        try await withEmptyTemporaryDatabase { _ in
            let manager = MenuBarManager()
            manager.noBaseline = true
            let missingRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("PrunrMissing-\(UUID().uuidString)", isDirectory: true)
            let trackedPath = TrackedPath(url: missingRoot, displayName: "Missing")

            let succeeded = await manager.loadInventory(trackedPathsOverride: [trackedPath])

            XCTAssertFalse(succeeded)
            XCTAssertTrue(manager.noBaseline)
            XCTAssertEqual(manager.errorMessage, "The scan did not finish. The folder could not be found.")
        }
    }

    @MainActor
    func testFirstScanOnAFullDiskSaysSoAndWorksOnceThereIsRoom() async throws {
        let root = try createTrackedPathDirectory(named: "PrunrFullDisk")
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<600 {
            let name = "file-with-a-rather-long-name-\(index)-\(String(repeating: "x", count: 80))"
            try Data("x".utf8).write(to: root.appendingPathComponent(name))
        }

        try await withEmptyTemporaryDatabase { _ in
            let pool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            try await pool.writeWithoutTransaction { db in
                let pages = try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 0
                try db.execute(sql: "PRAGMA max_page_count = \(pages)")
            }
            let manager = MenuBarManager()
            manager.noBaseline = true
            let trackedPath = TrackedPath(url: root, displayName: "Full")

            let succeeded = await manager.loadInventory(trackedPathsOverride: [trackedPath])

            XCTAssertFalse(succeeded)
            XCTAssertTrue(manager.noBaseline)
            XCTAssertEqual(
                manager.errorMessage,
                "The scan did not finish. Your disk is too full. Free up some space and try again."
            )
            let leftSnapshots = try await DatabaseManager.shared.fetchAllSnapshots()
            XCTAssertEqual(leftSnapshots.count, 0)

            try await pool.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA max_page_count = 1000000")
            }
            let retried = await manager.loadInventory(trackedPathsOverride: [trackedPath])
            XCTAssertTrue(retried)
            XCTAssertFalse(manager.noBaseline)
            XCTAssertNil(manager.errorMessage)
        }
    }

    func testScanFailureTextsAreShortAndNotTechnical() {
        let cause = NSError(domain: "Test", code: 7, userInfo: [NSLocalizedDescriptionKey: "SQLite error 13"])
        let errors: [any Error] = [
            ScanError.permissionDenied("/Volumes/Data"),
            ScanError.invalidPath,
            ScanError.stalled("/Volumes/Data/a"),
            ScanError.traversalFailed("/Volumes/Data/b"),
            ScanError.unknown(cause),
            cause
        ]
        for error in errors {
            let text = ScanError.panelText(for: error, freeBytes: 80_000_000_000)
            XCTAssertTrue(text.hasPrefix("The scan "), text)
            XCTAssertLessThan(text.count, 130, text)
            XCTAssertFalse(text.contains("SQLite"), text)
            XCTAssertFalse(text.contains("too full"), text)
        }
        XCTAssertTrue(
            ScanError.panelText(for: ScanError.stalled("/x"), freeBytes: nil).contains("If macOS asked you a question")
        )
    }

    func testPickedFolderIsPendingOnlyWhenItDiffers() {
        let documents = URL(fileURLWithPath: "/Users/sample/Documents", isDirectory: true)

        XCTAssertEqual(FolderChange.pending(picked: documents, currentPath: "/Users/sample")?.path, documents.path)
        XCTAssertNil(FolderChange.pending(picked: documents, currentPath: "/Users/sample/Documents"))
        XCTAssertNil(FolderChange.pending(picked: documents, currentPath: "/Users/sample/Documents/"))
    }

    @MainActor
    func testApplyingANewFolderSwitchesItAndLeavesNoOldHistory() async throws {
        let oldRoot = try createTrackedPathDirectory(named: "PrunrOldFolder")
        let newRoot = try createTrackedPathDirectory(named: "PrunrNewFolder")
        defer {
            try? FileManager.default.removeItem(at: oldRoot)
            try? FileManager.default.removeItem(at: newRoot)
        }

        try await withEmptyTemporaryDatabase { _ in
            try await self.withIsolatedTrackedPathSettings(mainBaseURL: oldRoot) {
                let settings = SettingsStore.shared
                _ = try await BaselineService.shared.createBaseline(trackedPath: settings.mainTrackedPath)
                let manager = MenuBarManager()
                await manager.checkBaseline()
                XCTAssertFalse(manager.noBaseline)

                try await manager.applyScopeChanges(newFolder: newRoot)

                XCTAssertEqual(settings.mainBasePath, newRoot.standardizedFileURL.path)
                XCTAssertFalse(settings.hasPendingScopeChanges)
                XCTAssertTrue(manager.noBaseline)
                XCTAssertFalse(manager.isScopeChangeInProgress)
                let snapshots = try await DatabaseManager.shared.fetchAllSnapshots()
                XCTAssertEqual(snapshots.count, 0)
            }
        }
    }

    @MainActor
    func testFolderStaysWhenScansDoNotStopForTheChange() async throws {
        let oldRoot = try createTrackedPathDirectory(named: "PrunrKeptFolder")
        let newRoot = try createTrackedPathDirectory(named: "PrunrRefusedFolder")
        defer {
            try? FileManager.default.removeItem(at: oldRoot)
            try? FileManager.default.removeItem(at: newRoot)
        }

        try await withEmptyTemporaryDatabase { _ in
            try await self.withIsolatedTrackedPathSettings(mainBaseURL: oldRoot) {
                let settings = SettingsStore.shared
                _ = try await BaselineService.shared.createBaseline(trackedPath: settings.mainTrackedPath)
                let manager = MenuBarManager()
                manager.isLoading = true

                do {
                    try await manager.applyScopeChanges(newFolder: newRoot, quiesceTimeout: .milliseconds(200))
                    XCTFail("Expected the change to be refused")
                } catch MenuBarManager.ScopeChangeError.scansDidNotStop {
                }

                XCTAssertEqual(settings.mainBasePath, oldRoot.standardizedFileURL.path)
                XCTAssertFalse(settings.hasPendingScopeChanges)
                let snapshots = try await DatabaseManager.shared.fetchAllSnapshots()
                XCTAssertEqual(snapshots.count, 1)
            }
        }
    }

    @MainActor
    func testMenuBarManagerRetainsDirtyWatcherBatchDuringFullScan() {
        let manager = MenuBarManager()
        manager.isLoading = true

        manager.recordFileWatcherChangeBatch(
            FSEventsWatcher.ChangeBatch(
                changedPaths: [],
                requiresFullRescan: false,
                dirtyReason: "directory-heavy",
                rawEventCount: 300
            )
        )

        XCTAssertTrue(manager.hasPendingRecentChanges)
        XCTAssertEqual(manager.pendingDirtyReason, "directory-heavy")
        XCTAssertTrue(manager.needsAuthoritativeReconciliation)
        XCTAssertNil(manager.lastScheduledRecentChangeRefreshDelay)
    }

    @MainActor
    func testPanelOpenEnrichesQuickInventoryWithRecentGrowth() async throws {
        let trackedRoot = try createTrackedPathDirectory(named: "PrunrQuickEnrichment")
        defer {
            try? FileManager.default.removeItem(at: trackedRoot)
        }

        try await withEmptyTemporaryDatabase { _ in
            try await self.withIsolatedTrackedPathSettings(mainBaseURL: trackedRoot) {
                let trackedPath = SettingsStore.shared.mainTrackedPath
                let snapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPath.id)
                let snapshotId = try XCTUnwrap(snapshot.id)
                try await DatabaseManager.shared.addEntries(
                    to: snapshotId,
                    entries: [
                        ScanResult(
                            path: trackedRoot.appendingPathComponent("project/node_modules/pkg/index.js").path,
                            sizeBytes: 8 * 1024 * 1024
                        )
                    ]
                )
                try await DatabaseManager.shared.rebuildWorkingSet(
                    from: snapshotId,
                    trackedPathId: trackedPath.id,
                    updatedAt: snapshot.createdAt
                )

                try await GrowthJournalService.shared.recordDeltas(
                    trackedPath: trackedPath,
                    deltas: [
                        DatabaseManager.JournalDeltaKey(category: .developer, subcategory: .nodeModules, unitKey: "place|/Users/tester/dev"): 2 * 1024 * 1024
                    ]
                )

                let manager = MenuBarManager()
                let loadedQuickInventory = await manager.loadQuickInventory()
                XCTAssertTrue(loadedQuickInventory)
                XCTAssertTrue(manager.changedCategories.isEmpty)

                await manager.loadInventoryFromLatestSnapshotIfStale()

                XCTAssertEqual(manager.changedCategories.first?.category, .developer)
                XCTAssertEqual(manager.changedCategories.first?.recentGrowthStory?.deltaBytes, 2 * 1024 * 1024)
            }
        }
    }

    @MainActor
    func testPanelOpenQuickInventoryPreservesLoadedGrowthRowsWhenTotalsMatch() async throws {
        let trackedRoot = try createTrackedPathDirectory(named: "PrunrQuickNoop")
        defer {
            try? FileManager.default.removeItem(at: trackedRoot)
        }

        try await withEmptyTemporaryDatabase { _ in
            try await self.withIsolatedTrackedPathSettings(mainBaseURL: trackedRoot) {
                let trackedPath = SettingsStore.shared.mainTrackedPath
                let snapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPath.id)
                let snapshotId = try XCTUnwrap(snapshot.id)
                try await DatabaseManager.shared.addEntries(
                    to: snapshotId,
                    entries: [
                        ScanResult(
                            path: trackedRoot.appendingPathComponent("project/node_modules/pkg/index.js").path,
                            sizeBytes: 8 * 1024 * 1024
                        )
                    ]
                )
                try await DatabaseManager.shared.rebuildWorkingSet(
                    from: snapshotId,
                    trackedPathId: trackedPath.id,
                    updatedAt: snapshot.createdAt
                )

                try await GrowthJournalService.shared.recordDeltas(
                    trackedPath: trackedPath,
                    deltas: [
                        DatabaseManager.JournalDeltaKey(category: .developer, subcategory: .nodeModules, unitKey: "place|/Users/tester/dev"): 2 * 1024 * 1024
                    ]
                )

                let manager = MenuBarManager()
                await manager.loadInventoryFromLatestSnapshotIfStale()
                let loadedInventory = manager.allCategories
                XCTAssertEqual(manager.changedCategories.first?.category, .developer)

                let loadedQuickInventory = await manager.loadQuickInventory()

                XCTAssertTrue(loadedQuickInventory)
                XCTAssertEqual(manager.allCategories, loadedInventory)
                XCTAssertEqual(manager.changedCategories.first?.recentGrowthStory?.deltaBytes, 2 * 1024 * 1024)
            }
        }
    }

    func testFSEventsWatcherClassifiesDirectoryHeavyAfterInternalFiltering() async throws {
        try await withEmptyTemporaryDatabase { _ in
            let dbPath = try XCTUnwrap(DatabaseManager.shared.databasePath)
            let internalDirectory = URL(fileURLWithPath: dbPath).deletingLastPathComponent()
            let dirFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
            let internalPaths = (0..<300).map { index in
                internalDirectory.appendingPathComponent("internal-\(index)", isDirectory: true).path
            }
            let internalFlags = Array(repeating: dirFlag, count: internalPaths.count)

            XCTAssertNil(FSEventsWatcher.classifyEvents(paths: internalPaths, flags: internalFlags))

            let externalPath = FileManager.default.temporaryDirectory
                .appendingPathComponent("external-\(UUID().uuidString).txt")
                .path
            let mixedBatch = FSEventsWatcher.classifyEvents(
                paths: internalPaths + [externalPath],
                flags: internalFlags + [FSEventStreamEventFlags(0)]
            )

            XCTAssertNil(mixedBatch?.dirtyReason)
            XCTAssertEqual(
                mixedBatch?.changedPaths,
                Set([URL(fileURLWithPath: externalPath).standardizedFileURL])
            )
        }
    }

    func testFileScannerSkipsRootLevelInternalFiles() async throws {
        try await withEmptyTemporaryDatabase { _ in
            let dbPath = try XCTUnwrap(DatabaseManager.shared.databasePath)
            let dbDirectory = URL(fileURLWithPath: dbPath).deletingLastPathComponent()
            var scannedPaths: [String] = []

            for try await result in FileScanner().scan(dbDirectory, ignoredNames: []) {
                scannedPaths.append(result.path)
            }

            XCTAssertFalse(scannedPaths.contains(dbPath))
            XCTAssertTrue(scannedPaths.allSatisfy { !PrunrInternalPaths.isInternalPath($0) })
        }
    }

    func testAddEntriesResolvesCaseOnlyPathRenameWithoutLookupFailure() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let snapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let snapshotId = try XCTUnwrap(snapshot.id)

            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [
                    ScanResult(path: "/Users/tester/Docs/Report.pdf", sizeBytes: 100)
                ]
            )

            // Case-only rename: UNIQUE COLLATE NOCASE keeps the old spelling; lookup must
            // still resolve the new requested casing (SCAN-02).
            try await DatabaseManager.shared.addEntries(
                to: snapshotId,
                entries: [
                    ScanResult(path: "/Users/tester/Docs/report.pdf", sizeBytes: 120)
                ]
            )

            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            let result = try await dbPool.read { db in
                let pathCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM paths") ?? 0
                let entryCount = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM snapshotEntry WHERE snapshotId = ?",
                    arguments: [snapshotId]
                ) ?? 0
                let newestSize = try Int64.fetchOne(
                    db,
                    sql: "SELECT MAX(sizeBytes) FROM snapshotEntry WHERE snapshotId = ?",
                    arguments: [snapshotId]
                )
                return (pathCount, entryCount, newestSize)
            }
            XCTAssertEqual(result.0, 1)
            XCTAssertEqual(result.1, 2)
            XCTAssertEqual(result.2, 120)
        }
    }

    func testScanBackpressureGateBoundsOutstandingAndUnblocksOnClose() async throws {
        let gate = ScanBackpressureGate(maxOutstanding: 2)

        await gate.waitToProduce()
        await gate.waitToProduce()

        async let blockedProduce = gate.waitToProduce()
        // Give the waiter time to park inside the gate before releasing capacity.
        try await Task.sleep(for: .milliseconds(40))
        await gate.release(1)
        let didProduce = await blockedProduce
        XCTAssertTrue(didProduce)

        // A second waiter remains blocked because the third producer consumed
        // the one released slot. Closing must release it without granting a slot.
        async let closedProduce = gate.waitToProduce()
        try await Task.sleep(for: .milliseconds(20))
        await gate.close()
        let producedAfterClose = await closedProduce
        XCTAssertFalse(producedAfterClose)
    }

    func testWorkingSetCategoryDeltasDeleteZeroTotalsWithoutReadback() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let trackedPath = TrackedPath(
                id: trackedPathId,
                url: URL(fileURLWithPath: "/Users/tester/dev"),
                displayName: "dev"
            )

            let baselineSnapshot = try await DatabaseManager.shared.createSnapshot(trackedPathId: trackedPathId)
            let baselineSnapshotId = try XCTUnwrap(baselineSnapshot.id)
            try await DatabaseManager.shared.addEntries(
                to: baselineSnapshotId,
                entries: [
                    ScanResult(path: "/Users/tester/dev/app/node_modules/react/index.js", sizeBytes: 400)
                ]
            )
            try await DatabaseManager.shared.rebuildWorkingSet(
                from: baselineSnapshotId,
                trackedPathId: trackedPathId
            )

            let deltasByCategory = try await DatabaseManager.shared.replaceWorkingSetSubtree(
                trackedPathId: trackedPathId,
                rootPath: "/Users/tester/dev/app",
                entries: []
            )
            XCTAssertEqual(
                deltasByCategory
                    .filter { $0.key.category == .developer && $0.key.subcategory == .nodeModules }
                    .values
                    .reduce(0, +),
                -400
            )

            try await GrowthJournalService.shared.recordDeltas(
                trackedPath: trackedPath,
                deltas: deltasByCategory,
                at: Date()
            )

            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            let rowCount = try await dbPool.read { db in
                try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM workingSetCategoryTotal WHERE trackedPathId = ?",
                    arguments: [trackedPathId.uuidString]
                )
            }
            XCTAssertEqual(rowCount, 0)
        }
    }

    private func categoryTotalsByCategory(snapshotId: Int64) async throws -> [GrowthCategory: Int64] {
        let items = try await DatabaseManager.shared.fetchCategoryTotals(for: snapshotId)
        return Dictionary(uniqueKeysWithValues: items.map { ($0.category, $0.currentSizeBytes) })
    }

    private func expectedCategoryTotals(_ entries: [ScanResult]) -> [GrowthCategory: Int64] {
        var totals: [GrowthCategory: Int64] = [:]
        for entry in entries {
            totals[GrowthCategory.categorize(path: entry.path), default: 0] += entry.sizeBytes
        }
        return totals
    }

    func testCompactDatabaseNowBackfillsCategoryTotalsTrimsOldEntriesAndKeepsHistory() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let otherPathId = UUID()
            let base = Date().addingTimeInterval(-3_600)

            func entries(_ prefix: String) -> [ScanResult] {
                [
                    ScanResult(path: "/Users/tester/dev/\(prefix)/a.bin", sizeBytes: 1_000),
                    ScanResult(path: "/Users/tester/Downloads/\(prefix)/b.zip", sizeBytes: 2_000)
                ]
            }

            var seeded: [(id: Int64, entries: [ScanResult])] = []
            for index in 0..<3 {
                let snapshotEntries = entries("main-\(index)")
                let id = try await self.seedCompleteSnapshot(
                    trackedPathIdText: trackedPathId.uuidString,
                    createdAt: base.addingTimeInterval(TimeInterval(index * 60)),
                    entries: snapshotEntries,
                    withCategoryTotals: false
                )
                seeded.append((id, snapshotEntries))
            }

            let presetId = try await self.seedCompleteSnapshot(
                trackedPathIdText: otherPathId.uuidString,
                createdAt: base,
                entries: entries("preset")
            )
            try await DatabaseManager.shared.replaceCategorySnapshots(
                snapshotId: presetId,
                totals: [.applications: 777]
            )

            let report = try await DatabaseCleanupService.shared.compactDatabaseNow()

            XCTAssertEqual(report.backfilledSnapshots, 2)
            XCTAssertEqual(report.snapshotEntrySnapshotsTrimmed, 2)
            XCTAssertEqual(report.orphanedPathsDeleted, 4)
            XCTAssertEqual(report.snapshotsDeleted, 0)
            XCTAssertGreaterThan(report.dbBytesAfter, 0)

            for item in seeded {
                let stored = try await self.categoryTotalsByCategory(snapshotId: item.id)
                XCTAssertEqual(stored, self.expectedCategoryTotals(item.entries))
            }
            let presetTotals = try await self.categoryTotalsByCategory(snapshotId: presetId)
            XCTAssertEqual(presetTotals, [.applications: 777])

            let oldestEntryCount = try await DatabaseManager.shared.fetchEntryCount(for: seeded[0].id)
            let middleEntryCount = try await DatabaseManager.shared.fetchEntryCount(for: seeded[1].id)
            let newestEntryCount = try await DatabaseManager.shared.fetchEntryCount(for: seeded[2].id)
            XCTAssertEqual([oldestEntryCount, middleEntryCount, newestEntryCount], [0, 0, 2])

            let remaining = try await DatabaseManager.shared.fetchAllSnapshots()
            XCTAssertEqual(remaining.count, 4)
        }
    }

    func testCompactDatabaseNowOnEmptyDatabaseReportsNothingDeleted() async throws {
        try await withEmptyTemporaryDatabase { _ in
            let report = try await DatabaseCleanupService.shared.compactDatabaseNow()

            XCTAssertEqual(report.backfilledSnapshots, 0)
            XCTAssertEqual(report.snapshotEntrySnapshotsTrimmed, 0)
            XCTAssertEqual(report.orphanedPathsDeleted, 0)
            XCTAssertEqual(report.snapshotsDeleted, 0)
        }
    }

    private func pragma(_ name: String) async throws -> Int64 {
        let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
        return try await dbPool.read { db in
            try Int64.fetchOne(db, sql: "PRAGMA \(name)") ?? 0
        }
    }

    private func seedThenDeleteBulk(trackedPathId: UUID) async throws {
        let entries = (0..<4_000).map {
            ScanResult(path: "/Users/tester/bulk/\(String(repeating: "x", count: 200))-\($0).bin", sizeBytes: 1_000)
        }
        let snapshotId = try await seedCompleteSnapshot(
            trackedPathIdText: trackedPathId.uuidString,
            createdAt: Date(),
            entries: entries
        )
        let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
        try await dbPool.write { db in
            try db.execute(sql: "DELETE FROM snapshot WHERE id = ?", arguments: [snapshotId])
            try db.execute(sql: "DELETE FROM paths")
        }
    }

    func testFreshDatabaseStartsInIncrementalAutoVacuum() async throws {
        try await withEmptyTemporaryDatabase { _ in
            let mode = try await DatabaseManager.shared.autoVacuumMode()
            XCTAssertEqual(mode, DatabaseManager.incrementalAutoVacuumMode)
        }
    }

    func testIncrementalAutoVacuumConversionIsOneTimeAndDropsFreePages() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            try await dbPool.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA auto_vacuum = NONE")
                try db.execute(sql: "VACUUM")
            }
            let legacyMode = try await DatabaseManager.shared.autoVacuumMode()
            XCTAssertEqual(legacyMode, 0)
            try await self.seedThenDeleteBulk(trackedPathId: trackedPathId)
            let freeBefore = try await self.pragma("freelist_count")
            XCTAssertGreaterThan(freeBefore, 0)

            let first = await DatabaseCleanupService.shared.convertToIncrementalAutoVacuumIfNeeded()
            XCTAssertEqual(first, .converted)
            let mode = try await DatabaseManager.shared.autoVacuumMode()
            XCTAssertEqual(mode, DatabaseManager.incrementalAutoVacuumMode)
            let freeAfter = try await self.pragma("freelist_count")
            XCTAssertEqual(freeAfter, 0)

            let second = await DatabaseCleanupService.shared.convertToIncrementalAutoVacuumIfNeeded()
            XCTAssertEqual(second, .alreadyIncremental)
        }
    }

    func testReclaimFreePagesShrinksIncrementalDatabaseWithoutFullVacuum() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            try await self.seedThenDeleteBulk(trackedPathId: trackedPathId)
            let pagesBefore = try await self.pragma("page_count")
            let freeBefore = try await self.pragma("freelist_count")
            XCTAssertGreaterThan(freeBefore, 0)

            let reclaimed = try await DatabaseCleanupService.shared.reclaimFreePages()

            let pageSize = try await self.pragma("page_size")
            let freeAfter = try await self.pragma("freelist_count")
            let expectedKept = freeBefore - DatabaseCleanupService.reclaimablePages(
                pageCount: pagesBefore,
                freelistCount: freeBefore
            )
            XCTAssertEqual(freeAfter, expectedKept)
            XCTAssertEqual(reclaimed, (freeBefore - freeAfter) * pageSize)
            XCTAssertGreaterThan(reclaimed, 0)
            let pagesAfter = try await self.pragma("page_count")
            XCTAssertEqual(pagesAfter, pagesBefore - (freeBefore - freeAfter))
        }
    }

    func testOrphanSnapshotTrimIgnoresIncompleteSnapshots() async throws {
        try await withEmptyTemporaryDatabase { _ in
            let entries = [ScanResult(path: "/Users/tester/orphan/a.bin", sizeBytes: 10)]
            let oldest = try await self.seedCompleteSnapshot(trackedPathIdText: "", createdAt: Date().addingTimeInterval(-300), entries: entries)
            let newestComplete = try await self.seedCompleteSnapshot(trackedPathIdText: "", createdAt: Date().addingTimeInterval(-200), entries: entries)
            let scanning = try await self.seedCompleteSnapshot(trackedPathIdText: "", createdAt: Date().addingTimeInterval(-100), entries: entries)
            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            try await dbPool.write { db in
                try db.execute(sql: "UPDATE snapshot SET lifecycle = 'scanning' WHERE id = ?", arguments: [scanning])
            }

            let trimmed = try await DatabaseCleanupService.shared.cleanupOldSnapshotEntries()

            XCTAssertEqual(trimmed, 1)
            let oldestCount = try await DatabaseManager.shared.fetchEntryCount(for: oldest)
            let newestCompleteCount = try await DatabaseManager.shared.fetchEntryCount(for: newestComplete)
            let scanningCount = try await DatabaseManager.shared.fetchEntryCount(for: scanning)
            XCTAssertEqual(oldestCount, 0)
            XCTAssertEqual(newestCompleteCount, 1)
            XCTAssertEqual(scanningCount, 1)
        }
    }

    func testMarkSnapshotCompleteRecordsEntryCount() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            let snapshotId = try await dbPool.write { db -> Int64 in
                try db.execute(
                    sql: "INSERT INTO snapshot (trackedPathId, createdAt, lifecycle) VALUES (?, ?, 'scanning')",
                    arguments: [trackedPathId.uuidString, Date()]
                )
                return db.lastInsertedRowID
            }

            try await DatabaseManager.shared.markSnapshotComplete(id: snapshotId, entryCount: 4_400_000)

            let stored = try await dbPool.read { db in
                try Row.fetchOne(db, sql: "SELECT lifecycle, entryCount FROM snapshot WHERE id = ?", arguments: [snapshotId])
                    .map { (lifecycle: $0["lifecycle"] as String? ?? "", entryCount: $0["entryCount"] as Int? ?? -1) }
            }
            XCTAssertEqual(stored?.lifecycle, "complete")
            XCTAssertEqual(stored?.entryCount, 4_400_000)
            let comparable = try await DatabaseManager.shared.fetchComparableEntryCount(for: snapshotId)
            XCTAssertEqual(comparable, 4_400_000)
        }
    }

    func testReclaimFreePagesLeavesLegacyDatabaseForTheConversion() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            try await dbPool.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA auto_vacuum = NONE")
                try db.execute(sql: "VACUUM")
            }
            try await self.seedThenDeleteBulk(trackedPathId: trackedPathId)
            let freeBefore = try await self.pragma("freelist_count")

            let reclaimed = try await DatabaseCleanupService.shared.reclaimFreePages()

            XCTAssertEqual(reclaimed, 0)
            let freeAfter = try await self.pragma("freelist_count")
            XCTAssertEqual(freeAfter, freeBefore)
        }
    }

    func testTrimmedPreviousSnapshotKeepsItsEntryCountForTheBaselineCheck() async throws {
        try await withEmptyTemporaryDatabase { trackedPathId in
            let base = Date().addingTimeInterval(-3_600)
            func entries(_ prefix: String) -> [ScanResult] {
                (0..<150).map { ScanResult(path: "/Users/tester/dev/\(prefix)/f-\($0).bin", sizeBytes: 10) }
            }
            let previousId = try await self.seedCompleteSnapshot(
                trackedPathIdText: trackedPathId.uuidString,
                createdAt: base,
                entries: entries("shared")
            )
            let latestId = try await self.seedCompleteSnapshot(
                trackedPathIdText: trackedPathId.uuidString,
                createdAt: base.addingTimeInterval(60),
                entries: entries("shared")
            )

            await DatabaseCleanupService.shared.performAutoCleanup()

            let previousPayload = try await DatabaseManager.shared.fetchEntryCount(for: previousId)
            XCTAssertEqual(previousPayload, 0, "only the newest payload is kept")
            let previousCount = try await DatabaseManager.shared.fetchComparableEntryCount(for: previousId)
            XCTAssertEqual(previousCount, 150)
            let latestCount = try await DatabaseManager.shared.fetchComparableEntryCount(for: latestId)
            XCTAssertEqual(latestCount, 150, "an untrimmed snapshot falls back to its live payload")

            let comparison = try await BaselineService.shared.resolveGrowthComparisonSnapshots(trackedPathId: trackedPathId)
            XCTAssertEqual(
                comparison,
                BaselineService.GrowthComparisonSnapshots(currentSnapshotId: latestId, baselineSnapshotId: previousId)
            )
        }
    }

    func testSnapshotEntryCountMigrationOnlyAddsANullableColumn() async throws {
        try await withEmptyTemporaryDatabase { _ in
            let dbPool = try XCTUnwrap(DatabaseManager.shared.dbPool)
            let shape = try await dbPool.read { db -> [Bool]? in
                guard let column = try db.columns(in: "snapshot").first(where: { $0.name == "entryCount" }) else {
                    return nil
                }
                return [column.isNotNull, column.defaultValueSQL == nil]
            }
            XCTAssertEqual(shape, [false, true], "entryCount is nullable with no default")
        }
    }
}

private extension RecentChangeService.RefreshResult {
    var deltasTotal: Int64 {
        guard case .updated(let deltas) = self else { return 0 }
        return deltas.values.reduce(0, +)
    }
}
