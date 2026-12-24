import Foundation
import os
import OSLog

/// Actor that orchestrates file scanning and stores results in the database
///
/// Provides a single entry point for scanning operations with batch transaction
/// inserts for high-performance storage (2000 items per batch).
actor ScanService {

    // MARK: - Properties

    /// Shared singleton instance
    static let shared = ScanService()

    /// The file scanner actor
    private let scanner = FileScanner()

    /// Database manager reference
    private let db = DatabaseManager.shared

    /// Number of scans currently in progress (parallel scans for independent paths).
    /// Drives the `isScanning` observable property.
    @MainActor private var activeScanCount = 0

    /// Whether any scan is currently in progress.
    /// `true` as soon as the first path scan starts; `false` once the last one finishes.
    @MainActor var isScanning: Bool { activeScanCount > 0 }

    /// Cancellation tokens for active scans, keyed per scan so one scan cannot reset
    /// or replace another scan's cancellation state.
    private var activeCancellationTokens: [UUID: ScanCancellationToken] = [:]

    /// Logger for scan operations
    private let logger = Logger(subsystem: "com.prunr.ScanService", category: "Scanning")

    private init() {}

    /// Cancels all currently-running scan operations.
    func cancelScan() {
        logger.info("Cancellation requested — stopping all active scans")
        for token in activeCancellationTokens.values {
            token.cancel()
        }
        logger.info("Cancellation signal sent")
    }

    private func throwIfCancelled(_ stage: String, token: ScanCancellationToken) throws {
        if token.isCancelled || Task.isCancelled {
            logger.info("Scan cancelled during \(stage)")
            throw ScanError.cancelled
        }
    }

    // MARK: - Types

    /// Progress updates during a scan operation
    struct ScanProgress: Sendable {
        /// The current path being scanned
        var currentPath: String

        /// Number of folders/files scanned so far
        var foldersScanned: Int

        /// The snapshot ID for this scan
        var currentSnapshotId: Int64?

        /// Estimated total files (time-based estimation for progress bar) (ISS-033)
        var totalFiles: Int

        /// Calculated progress percentage (0.0-1.0) based on time estimation (ISS-033)
        var percentage: Double

        /// Whether the percentage is based on a stable estimate.
        var hasReliableEstimate: Bool

        /// Partial category size totals accumulated so far during this scan.
        /// Populated every ~2 seconds so the UI can show categories filling in live.
        /// `nil` on progress updates that don't include a category snapshot (most updates).
        var categoryTotals: [GrowthCategory: Int64]?
    }

    // MARK: - Public API

    /// Captures free space for the volume containing the target URL using Apple's recommended API.
    /// Uses volumeAvailableCapacityForImportantUsageKey for accurate available space
    /// - Returns: Volume free space in bytes, or nil if unavailable
    static func captureVolumeFreeSpace(for url: URL? = nil) -> Int64? {
        let targetURL = (url ?? URL(fileURLWithPath: "/")).standardizedFileURL
        let resourceKeys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey]

        do {
            let resourceValues = try targetURL.resourceValues(forKeys: resourceKeys)
            if let capacity = resourceValues.volumeAvailableCapacityForImportantUsage {
                return Int64(capacity)
            }
        } catch {
            Logger.scan.error("Failed to capture volume free space: \(error.localizedDescription, privacy: .public)")
        }
        return nil
    }

    /// Scans a directory and stores results in a new database snapshot
    ///
    /// - Parameters:
    ///   - path: The file system path to scan
    ///   - trackedPathId: The ID of the TrackedPath this snapshot belongs to
    ///   - ignoredNames: Optional explicit ignore-name set for headless or test runs
    ///   - alsoWriteWorkingSet: When `true`, working-set rows are written inline during
    ///     the scan transaction (same DB write as snapshotEntry). The caller must NOT call
    ///     `rebuildWorkingSet` separately. Default is `false`.
    ///   - progress: Optional callback for progress updates
    /// - Returns: The completed Snapshot with all entries stored
    /// - Throws: ScanError if the path is invalid or scanning fails
    func scan(
        path: String,
        trackedPathId: UUID,
        ignoredNames: Set<String>? = nil,
        alsoWriteWorkingSet: Bool = false,
        progress: ((ScanProgress) -> Void)?
    ) async throws -> Snapshot {
        try await scanWithDrilldownIndex(
            path: path,
            trackedPathId: trackedPathId,
            ignoredNames: ignoredNames,
            alsoWriteWorkingSet: alsoWriteWorkingSet,
            progress: progress
        ).snapshot
    }

    /// A completed scan and the drilldown index it accumulated in memory, for
    /// `DatabaseManager.rebuildWorkingSet(from:trackedPathId:updatedAt:drilldownIndex:)`.
    struct ScanOutcome: Sendable {
        let snapshot: Snapshot
        let drilldownIndex: DrilldownIndexBuilder
        /// Set when the scan was asked to rebuild the history from file dates.
        let fileHistory: FileDateHistory?
        let entryCount: Int
        /// The outermost places the system would not let the scan read.
        let deniedRoots: [String]
    }

    func scanWithDrilldownIndex(
        path: String,
        trackedPathId: UUID,
        ignoredNames: Set<String>? = nil,
        alsoWriteWorkingSet: Bool = false,
        reconstructsFileHistory: Bool = false,
        completesSnapshot: Bool = true,
        skipLog: ScanSkipLog? = nil,
        priority: TaskPriority? = nil,
        progress: ((ScanProgress) -> Void)?
    ) async throws -> ScanOutcome {
        let scanID = UUID()
        let cancellationToken = ScanCancellationToken()
        activeCancellationTokens[scanID] = cancellationToken

        // Increment active scan counter (allows parallel scans for independent paths)
        let currentCount = await MainActor.run { () -> Int in
            activeScanCount += 1
            return activeScanCount
        }

        logger.info("Starting scan for path: \(path) (active: \(currentCount))")

        // Ensure the counter is decremented when this scan finishes (for any reason)
        defer {
            activeCancellationTokens.removeValue(forKey: scanID)
            logger.info("Scan cleanup complete for \(path)")
            Task { @MainActor in
                activeScanCount -= 1
            }
        }

        // Convert path to URL and validate
        let url = URL(fileURLWithPath: path)

        // Check if path exists
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            logger.error("Path does not exist: \(path)")
            throw ScanError.invalidPath
        }

        // Check if it's a directory
        guard isDirectory.boolValue else {
            logger.error("Path is not a directory: \(path)")
            throw ScanError.invalidPath
        }

        return try await withTaskCancellationHandler {
            try await self.scanBody(
                path: path,
                url: url,
                trackedPathId: trackedPathId,
                ignoredNames: ignoredNames,
                alsoWriteWorkingSet: alsoWriteWorkingSet,
                reconstructsFileHistory: reconstructsFileHistory,
                completesSnapshot: completesSnapshot,
                cancellationToken: cancellationToken,
                skipLog: skipLog,
                priority: priority,
                progress: progress
            )
        } onCancel: {
            cancellationToken.cancel()
        }
    }

    /// Inner scan body extracted so it can be wrapped with withTaskCancellationHandler
    private func scanBody(
        path: String,
        url: URL,
        trackedPathId: UUID,
        ignoredNames: Set<String>?,
        alsoWriteWorkingSet: Bool = false,
        reconstructsFileHistory: Bool = false,
        completesSnapshot: Bool = true,
        cancellationToken: ScanCancellationToken,
        skipLog: ScanSkipLog?,
        priority: TaskPriority?,
        progress: ((ScanProgress) -> Void)?
    ) async throws -> ScanOutcome {
        // Capture volume free space before creating snapshot
        let freeBytes = Self.captureVolumeFreeSpace(for: url)
        if let bytes = freeBytes {
            logger.debug("Captured volume free space: \(bytes) bytes")
        } else {
            logger.debug("Could not capture volume free space")
        }

        // Create new snapshot
        logger.debug("Creating new snapshot")
        let snapshot = try await db.createSnapshot(
            trackedPathId: trackedPathId,
            freeBytes: freeBytes,
            lifecycle: .scanning
        )
        guard let snapshotId = snapshot.id else {
            logger.error("Failed to create snapshot with ID")
            throw ScanError.unknown(NSError(
                domain: "ScanService",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create snapshot"]
            ))
        }
        logger.debug("Created snapshot ID: \(snapshotId)")

        // Batch insert configuration
        let batchSize = 10000
        var batch: [ScanResult] = []
        var count = 0
        var lastProgressUpdate = Date()
        var lastCategoryUpdate = Date()
        let categoryUpdateInterval: TimeInterval = 2.0 // Send partial category totals every ~2s
        var lastReportedPercentage = 0.03
        let progressUpdateInterval: TimeInterval = 0.25
        let historicalEntryEstimate = await historicalEntryEstimate(for: trackedPathId)
        var categoryTotals: [GrowthCategory: Int64] = [:]
        var drilldownIndex = DrilldownIndexBuilder()
        var fileHistory: FileDateHistory? = reconstructsFileHistory ? FileDateHistory(scanStart: snapshot.createdAt) : nil

        // Track scan start time for percentage estimation (ISS-033)
        let scanStartTime = Date()

        // Send initial progress update immediately to show progress bar (UAT-001 fix)
        if let progress = progress {
            let initialProgress = ScanProgress(
                currentPath: path,
                foldersScanned: 0,
                currentSnapshotId: snapshotId,
                totalFiles: 100, // Initial estimate
                percentage: 0.03,
                hasReliableEstimate: historicalEntryEstimate != nil,
                categoryTotals: nil // No category data yet at scan start
            )
            progress(initialProgress)
            logger.debug("Initial progress update sent")
        }

        let backpressure = ScanBackpressureGate(maxOutstanding: batchSize * 2)
        let deniedLog = ScanSkipLog()

        func accumulate(_ result: ScanResult) {
            batch.append(result)
            count += 1
            let category = result.category
            let normalizedPath = DatabaseManager.normalizePath(result.path)
            let unitKey = UnitResolver.resolve(path: normalizedPath)
            categoryTotals[category, default: 0] += result.sizeBytes
            drilldownIndex.add(
                path: normalizedPath,
                sizeBytes: result.sizeBytes,
                category: category,
                subcategory: result.subcategory,
                unitKey: unitKey
            )
            if let dates = result.fileDates {
                fileHistory?.add(
                    path: normalizedPath,
                    unitKey: unitKey,
                    sizeBytes: result.sizeBytes,
                    category: category,
                    subcategory: result.subcategory,
                    dates: dates
                )
            }
        }

        func insertBatch(_ stage: String) async throws {
            try throwIfCancelled("\(stage) preflight", token: cancellationToken)
            let batchCount = batch.count
            if alsoWriteWorkingSet {
                try await db.addEntriesWithWorkingSet(
                    to: snapshotId,
                    entries: batch,
                    trackedPathId: trackedPathId,
                    updatedAt: snapshot.createdAt,
                    cancellationToken: cancellationToken
                )
            } else {
                try await db.addEntries(to: snapshotId, entries: batch, cancellationToken: cancellationToken)
            }
            batch.removeAll()
            await backpressure.release(batchCount)
            try throwIfCancelled("\(stage) completion", token: cancellationToken)
        }

        do {
            // Stream scan results and accumulate into batches
            logger.debug("Starting file enumeration stream")
            let resolvedIgnoredNames = if let ignoredNames {
                ignoredNames
            } else {
                await MainActor.run { SettingsStore.shared.allScanIgnoreNames }
            }
            let stream = scanner.scan(
                url,
                ignoredNames: resolvedIgnoredNames,
                cancellationToken: cancellationToken,
                backpressure: backpressure,
                skipLog: deniedLog,
                priority: priority
            )

            for try await result in stream {
                // Check for cancellation (more frequent check)
                if cancellationToken.isCancelled || Task.isCancelled {
                    logger.info("Scan cancelled at item \(count)")
                    throw ScanError.cancelled
                }

                accumulate(result)

                if batch.count >= batchSize {
                    logger.debug("Inserting batch of \(batch.count) entries (total: \(count))")
                    try await insertBatch("batch insert")
                }

                // Report progress (throttled to every 250ms)
                if let progress = progress {
                    let now = Date()
                    if now.timeIntervalSince(lastProgressUpdate) >= progressUpdateInterval {
                        lastProgressUpdate = now

                        // Progress estimation with minimum visibility (ISS-033)
                        let elapsed = now.timeIntervalSince(scanStartTime)
                        var percentage: Double
                        let estimatedTotal: Int
                        let hasReliableEstimate: Bool
                        let minimumProgressFloor = 0.03
                        let filesPerSecond = Double(count) / max(elapsed, 0.25)

                        if let historicalEntryEstimate, historicalEntryEstimate > 0 {
                            let historicalTarget = Double(historicalEntryEstimate)
                            let growthBuffer = max(
                                historicalTarget * 0.03,
                                filesPerSecond * 1.5,
                                100.0
                            )
                            let bufferedTarget = max(
                                historicalTarget * 1.03,
                                Double(count) + growthBuffer
                            )
                            percentage = min(0.97, Double(count) / max(bufferedTarget, Double(count) + 1))
                            estimatedTotal = Int(bufferedTarget.rounded())
                            hasReliableEstimate = elapsed >= 0.75 && count >= max(100, historicalEntryEstimate / 20)
                        } else if elapsed >= 1.25 && count >= 500 {
                            // First-ever scans have no baseline count. Wait for a real throughput sample,
                            // then estimate using a shorter moving horizon so progress tracks visible work better.
                            let dynamicHorizon = max(3.5, min(7.0, 4.0 + log10(max(10.0, filesPerSecond))))
                            let estimated = Double(count) + (filesPerSecond * dynamicHorizon)
                            percentage = min(0.90, Double(count) / max(estimated, Double(count) + 1))
                            estimatedTotal = Int(estimated.rounded())
                            hasReliableEstimate = elapsed >= 2.5 && count >= 1_500
                        } else {
                            percentage = min(0.08, minimumProgressFloor + (elapsed * 0.012))
                            estimatedTotal = max(100, count)
                            hasReliableEstimate = false
                        }

                        percentage = max(lastReportedPercentage, percentage)
                        lastReportedPercentage = percentage

                        // Log progress for debugging hangs
                        if count % 10000 == 0 {
                            logger.debug("Scan progress: \(Int(percentage * 100))% (\(count) files, \(elapsed)s elapsed)")
                        }

                        // Include a category totals snapshot every ~2 seconds so the UI can
                        // show categories filling in live during the scan.
                        let shouldSendCategorySnapshot = now.timeIntervalSince(lastCategoryUpdate) >= categoryUpdateInterval
                        if shouldSendCategorySnapshot {
                            lastCategoryUpdate = now
                        }

                        let progressUpdate = ScanProgress(
                            currentPath: result.path,
                            foldersScanned: count,
                            currentSnapshotId: snapshotId,
                            totalFiles: estimatedTotal,
                            percentage: percentage,
                            hasReliableEstimate: hasReliableEstimate,
                            categoryTotals: shouldSendCategorySnapshot ? categoryTotals : nil
                        )
                        progress(progressUpdate)
                    }
                }
            }

            let deniedRoots = Self.outermostPaths(deniedLog.skippedPaths)
            for deniedPath in deniedLog.skippedPaths {
                skipLog?.record(deniedPath)
            }
            if !deniedRoots.isEmpty,
               let previousSnapshotId = try await db.fetchRecentSnapshots(trackedPathId: trackedPathId, limit: 1).first?.id {
                var carriedCount = 0
                for deniedRoot in deniedRoots {
                    var afterPath: String?
                    while true {
                        try throwIfCancelled("denied subtree carry-forward", token: cancellationToken)
                        let page = try await db.fetchEntries(
                            for: previousSnapshotId,
                            atOrBelow: deniedRoot,
                            afterPath: afterPath,
                            limit: batchSize
                        )
                        for entry in page {
                            accumulate(ScanResult(path: entry.path, sizeBytes: entry.sizeBytes))
                            if batch.count >= batchSize {
                                try await insertBatch("carried batch insert")
                            }
                        }
                        carriedCount += page.count
                        guard page.count == batchSize, let last = page.last else { break }
                        afterPath = last.path
                    }
                }
                logger.info("Carried \(carriedCount) entries forward from snapshot \(previousSnapshotId) for \(deniedRoots.count) denied subtrees")
            }

            if !batch.isEmpty {
                logger.debug("Inserting final batch of \(batch.count) entries")
                try await insertBatch("final batch insert")
            }

            // If we co-wrote the working set inline, write its category totals from the
            // in-memory categoryTotals dict (avoids a separate SQL GROUP BY over 2.2M rows).
            if alsoWriteWorkingSet {
                try throwIfCancelled("working set category totals preflight", token: cancellationToken)
                try await db.replaceWorkingSetCategoryTotals(
                    trackedPathId: trackedPathId,
                    totals: categoryTotals,
                    drilldownIndex: drilldownIndex,
                    updatedAt: snapshot.createdAt
                )
            }

            // Persist category totals while scan results are still hot in memory.
            try throwIfCancelled("category snapshot persistence preflight", token: cancellationToken)
            try await db.replaceCategorySnapshots(snapshotId: snapshotId, totals: categoryTotals)

            // Send final progress update at 100% completion (UAT-001 fix)
            // Include complete category totals so the UI can show final categories before
            // the post-scan inventory load replaces them.
            if let progress = progress {
                let finalProgress = ScanProgress(
                    currentPath: path,
                    foldersScanned: count,
                    currentSnapshotId: snapshotId,
                    totalFiles: count,
                    percentage: 1.0, // 100% complete
                    hasReliableEstimate: true,
                    categoryTotals: categoryTotals.isEmpty ? nil : categoryTotals
                )
                progress(finalProgress)
                logger.debug("Final progress update sent: \(count) files")
            }

            if completesSnapshot {
                try await db.markSnapshotComplete(id: snapshotId, entryCount: count)
            }
            let skippedCount = deniedLog.count
            logger.info("Scan completed successfully: \(count) files scanned, \(skippedCount) unreadable entries skipped")

            var completedSnapshot = snapshot
            if completesSnapshot {
                completedSnapshot.lifecycle = .complete
            }
            return ScanOutcome(snapshot: completedSnapshot, drilldownIndex: drilldownIndex, fileHistory: fileHistory, entryCount: count, deniedRoots: deniedRoots)

        } catch {
            // A failed DB write can stop consuming the stream before its normal
            // termination callback runs. Close the gate explicitly so a producer
            // parked on a full buffer is released before the scan unwinds.
            await backpressure.close()

            let cleanupOutlivesTaskCancellation = Task {
                try await self.db.deleteSnapshot(id: snapshotId)
                self.logger.info("Deleted incomplete snapshot ID: \(snapshotId)")
                if alsoWriteWorkingSet {
                    try await self.restoreWorkingSetAfterFailedInlineScan(trackedPathId: trackedPathId)
                }
            }
            do {
                try await cleanupOutlivesTaskCancellation.value
            } catch {
                logger.error("Failed to clean up incomplete scan state for snapshot ID \(snapshotId): \(error.localizedDescription)")
            }

            // Wrap errors appropriately
            if let scanError = error as? ScanError {
                if case .cancelled = scanError {
                    logger.info("Scan was cancelled")
                }
                throw scanError
            }

            if error is CancellationError {
                logger.info("Database write was cancelled")
                throw ScanError.cancelled
            }

            // Check for permission errors
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoPermissionError {
                logger.error("Permission denied for path: \(path)")
                throw ScanError.permissionDenied(path)
            }

            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError {
                logger.error("Out of disk space while scanning path: \(path)")
                let wrapped = NSError(
                    domain: "ScanService",
                    code: NSFileWriteOutOfSpaceError,
                    userInfo: [NSLocalizedDescriptionKey: "Out of disk space while writing scan data"]
                )
                throw ScanError.unknown(wrapped)
            }

            throw ScanError.unknown(error)
        }
    }

    static func outermostPaths(_ paths: [String]) -> [String] {
        let sorted = Set(paths.map(DatabaseManager.normalizePath)).sorted()
        var roots: [String] = []
        for path in sorted {
            if roots.contains(where: { $0 == "/" || path.hasPrefix($0 + "/") }) {
                continue
            }
            roots.append(path)
        }
        return roots
    }

    private func historicalEntryEstimate(for trackedPathId: UUID) async -> Int? {
        do {
            let snapshots = try await db.fetchRecentSnapshots(trackedPathId: trackedPathId, limit: 2)
            var candidateCounts: [Int] = []

            for snapshot in snapshots {
                guard let snapshotId = snapshot.id else { continue }
                let count = try await db.fetchEntryCount(for: snapshotId)
                if count > 0 {
                    candidateCounts.append(count)
                }
            }

            return candidateCounts.max()
        } catch {
            logger.debug("Could not load historical entry estimate: \(error.localizedDescription)")
            return nil
        }
    }

    private func restoreWorkingSetAfterFailedInlineScan(trackedPathId: UUID) async throws {
        if let latestSnapshotId = try await db.restoreWorkingSetFromLatestSnapshotOrClear(trackedPathId: trackedPathId) {
            logger.info("Restored working set from latest complete snapshot \(latestSnapshotId)")
        } else {
            logger.info("Cleared working set because failed scan had no previous snapshot")
        }
    }
}

/// What the last completed scan of a tracked path could not measure: places
/// the system would not let it read, and places the skip rules of that time
/// left out. When a later scan reads such a place for the first time, nobody
/// can tell what is new in it, so its files count in the sizes and not as
/// growth. Until that scan has run, the watcher leaves the place alone too.
struct ScanCoverage: Codable, Equatable, Sendable {
    /// The snapshot this describes. A record for another snapshot is stale
    /// (an older version of the app has scanned since) and is not used.
    var snapshotId: Int64
    var rulesVersion: Int
    /// Places that have never been readable. A folder that was read before and
    /// is denied now is not one of them: its last known files are carried over.
    var unreadableRoots: Set<String>

    /// True when the last scan did not measure `path`.
    func missed(_ path: String) -> Bool {
        ScanSkipRules.skipped(path, inVersion: rulesVersion) || unreadableRoots.containsPathOrAncestor(of: path)
    }

    /// True when everything a journal key stands for was missed.
    func missed(unitKey: String) -> Bool {
        UnitKey(rawValue: unitKey).map { missed($0.rootPath) } ?? false
    }
}

extension ScanCoverage {
    private static let defaultsKey = "scanCoverageByTrackedPath"

    /// What the scan behind `snapshotId`, the newest one, did not measure.
    static func load(trackedPathId: UUID, snapshotId: Int64, home: String = UnitResolver.defaultHome) async throws -> ScanCoverage {
        if let stored = stored(trackedPathId: trackedPathId), stored.snapshotId == snapshotId {
            return stored
        }
        let guess = Guess(trackedPathId: trackedPathId, snapshotId: snapshotId, hasAccess: canList(home + fullAccessFolder))
        let known = guesses.withLock { $0[guess] }
        let folders: Set<String>
        if let known {
            folders = known
        } else {
            folders = try await unrecordedPrivateFolders(snapshotId: snapshotId, home: home, hasAccess: guess.hasAccess)
            guesses.withLock { $0[guess] = folders }
        }
        return ScanCoverage(snapshotId: snapshotId, rulesVersion: 1, unreadableRoots: folders)
    }

    static func hasRecord(trackedPathId: UUID, snapshotId: Int64) -> Bool {
        stored(trackedPathId: trackedPathId)?.snapshotId == snapshotId
    }

    func save(trackedPathId: UUID) {
        var records = HistoryStart.store.dictionary(forKey: Self.defaultsKey) ?? [:]
        records[trackedPathId.uuidString] = try? JSONEncoder().encode(self)
        HistoryStart.store.set(records, forKey: Self.defaultsKey)
    }

    static func reset() {
        HistoryStart.store.removeObject(forKey: defaultsKey)
    }

    private static func stored(trackedPathId: UUID) -> ScanCoverage? {
        let records = HistoryStart.store.dictionary(forKey: defaultsKey)
        return (records?[trackedPathId.uuidString] as? Data).flatMap { try? JSONDecoder().decode(ScanCoverage.self, from: $0) }
    }

    /// Every account has this folder, and only Full Disk Access opens it.
    /// Looking at it never makes macOS ask.
    private static let fullAccessFolder = "/Library/Application Support/com.apple.TCC"

    /// Until the first scan writes a record, every watcher batch asks again.
    private struct Guess: Hashable {
        let trackedPathId: UUID
        let snapshotId: Int64
        let hasAccess: Bool
    }

    private static let guesses = OSAllocatedUnfairLock(initialState: [Guess: Set<String>]())

    /// Snapshots from before these records do not say what was denied. With no
    /// trace of `fullAccessFolder`, the other folders macOS can refuse are
    /// unknown as well when the snapshot has nothing in them.
    private static func unrecordedPrivateFolders(snapshotId: Int64, home: String, hasAccess: Bool) async throws -> Set<String> {
        let db = DatabaseManager.shared
        guard try await !db.hasSnapshotEntries(snapshotId: snapshotId, below: home + fullAccessFolder) else {
            return []
        }
        var folders = [
            fullAccessFolder, "/Library/Messages", "/Library/Safari", "/Library/Application Support/MobileSync",
            "/Desktop", "/Documents", "/Downloads"
        ].map { home + $0 }
        // macOS may ask when another app's data is looked at, so only with access.
        if hasAccess, let scannedAt = try await db.fetchSnapshotCreatedAt(snapshotId: snapshotId) {
            for parent in ["/Library/Containers", "/Library/Group Containers"] {
                folders += subfolders(of: home + parent, createdBefore: scannedAt)
            }
        }
        var unknown: Set<String> = []
        for folder in folders {
            let isKnown = try await db.hasSnapshotEntries(snapshotId: snapshotId, below: folder)
            if !isKnown { unknown.insert(folder) }
        }
        return unknown
    }

    private static func canList(_ folder: String) -> Bool {
        guard let directory = opendir(folder) else { return false }
        closedir(directory)
        return true
    }

    private static func subfolders(of parent: String, createdBefore date: Date) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? []
        return names.map { parent + "/" + $0 }.filter { path in
            var info = stat()
            guard lstat(path, &info) == 0 else { return false }
            return FileDates(info).birth < date.timeIntervalSince1970
        }
    }
}

extension Set<String> {
    /// True when the set holds `path` or a folder above it.
    func containsPathOrAncestor(of path: String) -> Bool {
        guard !isEmpty else { return false }
        var current = path[...]
        while !current.isEmpty {
            if contains(String(current)) { return true }
            guard let slash = current.lastIndex(of: "/") else { return false }
            current = current[..<slash]
        }
        return contains("/")
    }
}
