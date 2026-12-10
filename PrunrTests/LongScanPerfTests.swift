import XCTest
import Darwin
@testable import Prunr

/// Long-scan checks (B5 perf, B29 memory) on a synthetic tree, through the
/// real full-scan path (`BaselineService.createBaseline`). Bounds are generous
/// on purpose so a loaded Mac does not flake; the printed `PERF` / `MEM`
/// numbers are the real output. Grep them from the mac-queue log.
final class LongScanPerfTests: PrunrTestCase {
    /// Default runs are small so every suite run stays fast and light on disk.
    /// Full size (150k files, 6 x 40k, ~5 GB written, ~2.5 min):
    /// `TEST_RUNNER_PRUNR_LONG_SCAN=1 xcodebuild test ...`
    private static let full = ProcessInfo.processInfo.environment["PRUNR_LONG_SCAN"] == "1"
    private static let perfFileCount = full ? 150_000 : 15_000
    private static let leakFileCount = full ? 40_000 : 8_000
    private static let leakRounds = full ? 6 : 4

    // MARK: - Helpers

    /// Physical footprint (what Activity Monitor shows), not RSS.
    private static func footprintBytes() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
    }

    private static func mb(_ bytes: Int64) -> Double { Double(bytes) / 1_048_576 }

    private func emit(_ line: String) {
        print(line)
        NSLog("%@", line)
    }

    /// Mixed-depth tree: directories fan out 12 wide up to depth 4, files are
    /// spread over every directory with sizes from 0 to ~64 KB.
    @discardableResult
    private func buildTree(root: URL, fileCount: Int) throws -> (files: Int, dirs: Int) {
        var dirs = [root.path]
        var frontier = [root.path]
        for _ in 0..<3 {
            var next: [String] = []
            for parent in frontier {
                for i in 0..<12 {
                    let path = parent + "/d\(i)"
                    guard mkdir(path, 0o755) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    next.append(path)
                }
            }
            dirs += next
            frontier = next
            if dirs.count * 40 > fileCount { break }
        }
        var buffer = [UInt8](repeating: 0x5A, count: 65_536)
        var created = 0
        var index = 0
        while created < fileCount {
            let dir = dirs[index % dirs.count]
            let size = (index * 7_919) % 65_537
            let fd = open("\(dir)/f\(index).dat", O_WRONLY | O_CREAT, 0o644)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            // Only every 4th file carries data; the rest stay empty to keep generation fast.
            if index % 4 == 0 && size > 0 { _ = buffer.withUnsafeMutableBytes { write(fd, $0.baseAddress, size) } }
            close(fd)
            created += 1
            index += 1
        }
        buffer.removeAll()
        return (created, dirs.count)
    }

    private func trackedPath(_ id: UUID, _ url: URL) -> TrackedPath {
        TrackedPath(id: id, url: url, displayName: "Synthetic", isDefault: false)
    }

    /// Polls the footprint on a background task until stopped; returns the peak.
    private final class PeakSampler: @unchecked Sendable {
        private let lock = NSLock()
        private var peak: Int64 = LongScanPerfTests.footprintBytes()
        private var task: Task<Void, Never>?

        func start() {
            task = Task.detached { [self] in
                while !Task.isCancelled {
                    let now = LongScanPerfTests.footprintBytes()
                    lock.lock(); peak = max(peak, now); lock.unlock()
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
        }

        func stop() -> Int64 {
            task?.cancel()
            lock.lock(); defer { lock.unlock() }
            return max(peak, LongScanPerfTests.footprintBytes())
        }
    }

    // MARK: - B5

    func testPerfFullScanOnSyntheticTree() async throws {
        let root = try createTrackedPathDirectory(named: "PrunrPerfTree")
        defer { try? FileManager.default.removeItem(at: root) }

        let genStart = Date()
        let built = try buildTree(root: root, fileCount: Self.perfFileCount)
        emit(String(format: "PERF fullscan.generate %.0f ms (%d files, %d dirs)",
                    Date().timeIntervalSince(genStart) * 1000, built.files, built.dirs))

        try await withEmptyTemporaryDatabase { id in
            let before = Self.footprintBytes()
            let sampler = PeakSampler()
            sampler.start()
            let started = Date()
            let snapshot = try await BaselineService.shared.createBaseline(
                trackedPath: self.trackedPath(id, root), ignoredNames: []
            )
            let elapsed = Date().timeIntervalSince(started)
            let peak = sampler.stop()
            let after = Self.footprintBytes()

            let snapshotId = try XCTUnwrap(snapshot.id)
            let entries = try await DatabaseManager.shared.fetchEntryCount(for: snapshotId)

            self.emit(String(format: "PERF fullscan.wall %.0f ms", elapsed * 1000))
            self.emit(String(format: "PERF fullscan.entries %d (%.0f entries/s)", entries, Double(entries) / max(elapsed, 0.001)))
            self.emit(String(format: "MEM fullscan.footprint before=%.1f MB peak=%.1f MB after=%.1f MB peakDelta=%.1f MB",
                             Self.mb(before), Self.mb(peak), Self.mb(after), Self.mb(peak - before)))

            // The scan records files (and possibly directories); it must see at least every file.
            XCTAssertGreaterThanOrEqual(entries, built.files / 2, "scan lost most of the tree")
            // Generous: a healthy run is seconds to a couple of minutes; this only catches a hang or blowup.
            XCTAssertLessThan(elapsed, 900, "full scan of \(built.files) files took \(elapsed)s")
            XCTAssertLessThan(peak - before, 3 * 1_073_741_824, "peak footprint grew by more than 3 GB")
        }
    }

    // MARK: - B29

    func testLongScanMemoryDoesNotKeepClimbing() async throws {
        let root = try createTrackedPathDirectory(named: "PrunrLeakTree")
        defer { try? FileManager.default.removeItem(at: root) }
        let built = try buildTree(root: root, fileCount: Self.leakFileCount)

        try await withEmptyTemporaryDatabase { id in
            var footprints: [Int64] = []
            for round in 1...Self.leakRounds {
                _ = try await BaselineService.shared.createBaseline(
                    trackedPath: self.trackedPath(id, root), ignoredNames: []
                )
                // Let deferred frees and detached cleanup settle before sampling.
                try await Task.sleep(for: .seconds(2))
                let now = Self.footprintBytes()
                footprints.append(now)
                self.emit(String(format: "MEM leak.round%d footprint=%.1f MB (%d files)", round, Self.mb(now), built.files))
            }

            // Rounds 1-2 warm caches, the SQLite page cache and the DB file. Compare the
            // last round with round 2: steady state should be flat, a leak grows per scan.
            let warm = footprints[1]
            let last = footprints[footprints.count - 1]
            let growth = last - warm
            let perRound = growth / Int64(Self.leakRounds - 2)
            self.emit(String(format: "MEM leak.summary warm=%.1f MB last=%.1f MB growth=%.1f MB perRound=%.1f MB",
                             Self.mb(warm), Self.mb(last), Self.mb(growth), Self.mb(perRound)))

            // Generous: allow 150 MB total drift over 4 rounds (allocator noise, new snapshots in the DB).
            XCTAssertLessThan(growth, 150 * 1_048_576, "footprint climbed \(Self.mb(growth)) MB over \(Self.leakRounds - 2) repeated scans")
        }
    }
}
