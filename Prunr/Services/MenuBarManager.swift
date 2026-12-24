import AppKit
import OSLog
import SwiftUI

// MARK: - Custom Panel for Arrow-less Dropdown

/// A custom panel that looks like native macOS menu bar dropdowns (no arrow)
final class DropdownPanel: NSPanel {
    var closesOnResignKey = true
    private var onClose: (() -> Void)?

    /// The glass background container. On macOS 26 this is an `NSGlassEffectView`
    /// (Liquid Glass); on older systems an `NSVisualEffectView`. Swap content via
    /// `setContent(_:)` rather than touching subviews directly.
    private let glassContainer: NSView

    init(contentView: NSView, onClose: @escaping () -> Void) {
        self.onClose = onClose

        let frame = NSRect(x: 0, y: 0, width: 320, height: 480)
        contentView.frame = frame
        contentView.autoresizingMask = [.width, .height]

        // Background: Liquid Glass on macOS 26 (matches native Sound/Wi-Fi menu
        // refraction + blur), falling back to the `.menu` material on older macOS.
        if #available(macOS 26.0, *) {
            let glassView = NSGlassEffectView(frame: frame)
            glassView.cornerRadius = 16
            glassView.contentView = contentView
            // Clip the glass + its content to the rounded shape; without this the
            // view's square backing shows non-rounded corners on light backgrounds.
            glassView.wantsLayer = true
            glassView.layer?.cornerRadius = 16
            glassView.layer?.cornerCurve = .continuous
            glassView.layer?.masksToBounds = true
            self.glassContainer = glassView
        } else {
            let visualEffectView = NSVisualEffectView(frame: frame)
            visualEffectView.blendingMode = .behindWindow
            visualEffectView.material = .menu
            visualEffectView.state = .active
            visualEffectView.wantsLayer = true
            visualEffectView.layer?.cornerRadius = 16
            visualEffectView.layer?.cornerCurve = .continuous
            visualEffectView.layer?.masksToBounds = true
            visualEffectView.layer?.borderWidth = 0.5
            visualEffectView.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
            visualEffectView.addSubview(contentView)
            self.glassContainer = visualEffectView
        }

        super.init(
            contentRect: frame,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )

        self.contentView = glassContainer
        self.isFloatingPanel = true
        self.level = .statusBar
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        self.isMovableByWindowBackground = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true

        // Observe when window loses key status
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidResignKey),
            name: NSWindow.didResignKeyNotification,
            object: self
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidResignActive),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Swaps the panel's inner content, handling both the Liquid Glass
    /// (`NSGlassEffectView.contentView`) and legacy (subview) backgrounds.
    func setContent(_ view: NSView) {
        view.frame = glassContainer.bounds
        view.autoresizingMask = [.width, .height]
        if #available(macOS 26.0, *), let glass = glassContainer as? NSGlassEffectView {
            glass.contentView = view
        } else {
            glassContainer.subviews.forEach { $0.removeFromSuperview() }
            glassContainer.addSubview(view)
        }
    }

    @objc private func windowDidResignKey(_ notification: Notification) {
        // Close panel when it loses key status (user clicked outside)
        if closesOnResignKey, isVisible {
            orderOut(nil)
            onClose?()
        }
    }

    @objc private func applicationDidResignActive(_ notification: Notification) {
        guard closesOnResignKey, isVisible else { return }
        orderOut(nil)
        onClose?()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
@Observable
final class MenuBarManager: NSObject {
    /// The categories view lists today's sizes, biggest first; equal sizes
    /// sort by name. What changed is the change list's job, not this order's.
    private static func inventorySortsBefore(_ lhs: CategoryInventoryItem, _ rhs: CategoryInventoryItem) -> Bool {
        if lhs.currentSizeBytes == rhs.currentSizeBytes {
            return lhs.category.displayName.localizedStandardCompare(rhs.category.displayName) == .orderedAscending
        }
        return lhs.currentSizeBytes > rhs.currentSizeBytes
    }

    private var statusItem: NSStatusItem?
    var panel: DropdownPanel?
    var isPopoverShown = false
    private(set) var presentationStale = false
    private(set) var inventoryReloadCount = 0
    private(set) var changeFeedRefreshCount = 0
    var usePanel = true // Use panel instead of popover for native dropdown look

    // For debugging menubar click reliability (ISS-013)
    private var lastClickTimestamp: Date?
    private let clickDebounceInterval: TimeInterval = 0.1 // 100ms

    private static let logger = Logger(subsystem: "com.prunr.MenuBarManager", category: "Reconciliation")
    private static let enableSilentFullReconciliation = true
    private static let enableAutomaticFileWatcher = true
    /// Extra full scans and folder reads may take at most this share of the time.
    private static let maxReadingShare = 0.03
    private static let minimumOwedScanPause: TimeInterval = 60 * 60
    /// Assumed until a scan was measured: a pause of five and a half hours.
    private static let assumedFullScanDuration: TimeInterval = 10 * 60
    /// Refresh does not repeat a full scan that just ended.
    private static let refreshRescanPause: TimeInterval = 5 * 60
    private static let failedFullScanInitialBackoff: TimeInterval = 60
    private static let failedFullScanMaximumBackoff: TimeInterval = 6 * 60 * 60
    private static let maxPendingRecentChangePaths = 50_000
    /// Shorter gaps in watching, such as an update's relaunch, need no full scan.
    private static let watchGapThreshold: TimeInterval = 10 * 60
    private static let watchGapScanDelay: TimeInterval = 60
    private static let listCompleteThroughKey = "listCompleteThrough"
    private static let lastFullScanDurationKey = "lastFullScanDuration"
    private static let watchDefaults: UserDefaults = {
        guard TestHost.isActive else { return .standard }
        return UserDefaults(suiteName: SettingsStore.testSuiteName) ?? .standard
    }()
    private static let deferredCleanupDelay: TimeInterval = 5 * 60
    private static let cleanupSkipAfterFullScanWindow: TimeInterval = 30

    /// Baseline service for growth tracking
    private let baselineService = BaselineService.shared
    private let recentChangeService = RecentChangeService.shared
    private let growthJournalService = GrowthJournalService.shared

    /// Right-click menu
    private var contextMenu: NSMenu?
    private weak var checkForUpdatesMenuItem: NSMenuItem?
    private var panelAutoCloseSuspensionCount = 0
    @ObservationIgnored
    private var checkForUpdatesHandler: ((Any?) -> Void)?
    @ObservationIgnored
    private var checkForUpdatesInBackgroundHandler: (() -> Void)?
    @ObservationIgnored
    private var updaterSettings: UpdaterSettings?
    private static let sparkleLastCheckTimeKey = "SULastCheckTime"
    private static let panelOpenUpdateCheckCooldown: TimeInterval = 60 * 60
    var isUpdaterAvailable = false
    var isUpdateAvailable = false
    private(set) var availableUpdateShortVersion: String?
    private var dismissedUpdateBannerToken: String?

    private static let dismissedUpdateBannerTokenKey = "dismissedUpdateBannerToken"

    var showsUpdateAvailableBanner: Bool {
        guard isUpdaterAvailable, isUpdateAvailable,
              let version = availableUpdateShortVersion,
              let build = availableUpdateBuildVersion else {
            return false
        }
        return dismissedUpdateBannerToken != updateBannerToken(shortVersion: version, buildVersion: build)
    }

    private var availableUpdateBuildVersion: String?

    // MARK: - Scan & Growth Logic (Moved from ViewModel)

    // Single source of truth for all category inventory items.
    // Views read `sortedCategories` (computed from this).
    var allCategories: [CategoryInventoryItem] = []

    /// Categories by size, biggest first. Each row carries its signed change
    /// this week, or none.
    var sortedCategories: [CategoryInventoryItem] {
        allCategories.sorted(by: Self.inventorySortsBefore)
    }

    /// Categories whose |delta| clears the presentation floor, i.e. the rows
    /// that render a change line. Feeds the diagnostics growing/stable counts.
    var changedCategories: [CategoryInventoryItem] {
        sortedCategories.filter {
            abs($0.recentGrowthStory?.deltaBytes ?? 0) >= GrowthJournalService.presentationFloorBytes
        }
    }
    var hasDisplayableInventory: Bool {
        !allCategories.isEmpty
    }

    /// The change list: one row per place and day. Nil until the first read
    /// finishes (unknown); `.failed` when history could not be read. A rescan
    /// never clears it: the last list stays until a new read replaces it.
    var changeFeed: ChangeFeedResult?
    /// Free space the snapshots of the primary path recorded, read with the
    /// change list. Nil until read or when the read failed: past dates then
    /// show no value.
    var storageHistory: StorageHistory?
    @ObservationIgnored
    private var changeFeedRefreshTask: Task<Void, Never>?
    private static let changeFeedInterval: Duration = .seconds(2)
    var reconciliationResult: DiskAccountingResult? = nil // Free-space accounting data
    var isDrilledDown: Bool = false // Tracks if user is in category detail view (ISS-037)
    var selectedInventoryCategory: CategoryInventoryItem? = nil // New inventory-based drill-down selection
    var selectedSubcategory: SubcategoryGroup? = nil
    var isSubcategoryDrillDown: Bool = false

    /// While true, `reconcileDrillDownSelection()` is skipped so inventory refreshes do not collapse drill-down mid-slide.
    var isDrillDownTransitionAnimating: Bool = false
    var hasQueuedDrilldownTransition: Bool = false
    var canStartDrilldownTransition: Bool {
        !isDrillDownTransitionAnimating && !hasQueuedDrilldownTransition
    }
    /// Gate for full traversals that touch protected folders.
    var isPermissionConfirmedForProtectedTraversal = false
    /// Most recent paths that failed with permission errors during runtime operations.
    var runtimeBlockedLocations: [String] = []
    let drilldownStore = DrilldownStore()
    var subcategoryGroupsByCategory: [GrowthCategory: [SubcategoryGroup]] {
        drilldownStore.groupsByCategory
    }
    private var isDrilldownIndexRebuildRunning = false
    var isUpdatingDrilldownIndex: Bool {
        isDrilldownIndexRebuildRunning && drilldownStore.isBuilding
    }
    @ObservationIgnored
    private var drilldownRefillTask: Task<Void, Never>?
    private static let drilldownRefillInterval: Duration = .seconds(2)
    private var currentInventorySnapshotIDsByPath: [UUID: Int64] = [:]
    /// "Since" anchor for accumulated growth — the baseline snapshot date.
    /// Re-anchors to ~now after Accept/Reset. Nil when no baseline exists.
    var growthBaselineDate: Date?
    var monitoredPathName: String = ""

    enum FooterActivity: Equatable {
        enum FullScanPhase: Equatable {
            case scanning
            case finalizing
        }

        case fullScan(phase: FullScanPhase, percentage: Int?)
        case idle

        var text: String {
            switch self {
            case .fullScan(.scanning, let percentage):
                if let percentage {
                    return "Scanning \(percentage)%"
                }
                return "Scanning…"
            case .fullScan(.finalizing, _):
                return "Finalizing scan…"
            case .idle:
                return ""
            }
        }

        var isFullScan: Bool {
            if case .fullScan = self {
                return true
            }
            return false
        }

        var progress: Double? {
            if case .fullScan(.scanning, let percentage?) = self {
                return Double(percentage) / 100
            }
            return nil
        }
    }

    /// The footer should describe work that is happening now, without treating a
    /// queued watcher batch as an active scan.
    var footerActivity: FooterActivity {
        if isLoading || isAutoScanning || isReconciling {
            if scanProgress.hasPrefix("Finalizing") {
                return .fullScan(phase: .finalizing, percentage: nil)
            }
            let percentage = hasReliableScanProgressEstimate
                ? Int((max(0, min(1, scanProgressPercentage)) * 100).rounded())
                : nil
            return .fullScan(phase: .scanning, percentage: percentage)
        }
        return .idle
    }

    var enabledPathCount: Int {
        SettingsStore.shared.enabledTrackedPaths.count
    }

    private struct GrowthPresentationState {
        let allCategories: [CategoryInventoryItem]
    }

    /// Extract folder name from path for tag display
    private func folderName(from path: URL) -> String {
        let lastComponent = path.lastPathComponent
        return lastComponent.isEmpty ? "Root" : lastComponent
    }

    /// Get folder names for all enabled paths
    var folderNames: [String] {
        SettingsStore.shared.enabledTrackedPaths.map { folderName(from: $0.url) }
    }
    private var scanTrackedPathOrderByID: [UUID: Int] = [:]
    private var scanTrackedPathCount = 0
    private var scanFilesScannedByPathID: [UUID: Int] = [:]

    var monitoredPathDisplay: String {
        // Full path for header display with tilde notation (e.g., "~/dev" instead of "/Users/username/dev")
        if let path = primaryTrackedPath() {
            let fullPath = path.url.path
            let homePath = FileManager.default.homeDirectoryForCurrentUser.path

            // Convert to tilde path if in home directory
            if fullPath.hasPrefix(homePath) {
                let relativePath = String(fullPath.dropFirst(homePath.count))
                let cleanRelativePath = relativePath.hasPrefix("/") ? String(relativePath.dropFirst()) : relativePath
                return "~/" + cleanRelativePath
            }

            return fullPath
        }
        return "No path configured"
    }

    private func primaryTrackedPath(from paths: [TrackedPath]? = nil) -> TrackedPath? {
        let candidates = effectiveTrackedPaths(from: paths ?? SettingsStore.shared.enabledTrackedPaths)
        guard !candidates.isEmpty else { return nil }

        if let mainPath = candidates.first(where: { $0.id == ScanPathPreset.mainBasePathID }) {
            return mainPath
        }

        let overviewPaths = candidates.filter { !SettingsStore.shared.isCommonPath($0) }
        if let overviewPath = overviewPaths.max(by: { trackedPathPriority($0) < trackedPathPriority($1) }) {
            return overviewPath
        }

        return preferredTrackedPath(from: candidates)
    }

    private func prepareAggregateScanProgress(for trackedPaths: [TrackedPath]) {
        scanTrackedPathOrderByID = Dictionary(
            uniqueKeysWithValues: trackedPaths.enumerated().map { index, trackedPath in
                (trackedPath.id, index)
            }
        )
        scanTrackedPathCount = trackedPaths.count
        scanFilesScannedByPathID = [:]
    }

    private func resetAggregateScanProgress() {
        scanTrackedPathOrderByID = [:]
        scanTrackedPathCount = 0
        scanFilesScannedByPathID = [:]
    }

    private func applyAggregateScanProgress(for trackedPath: TrackedPath, progress: ScanService.ScanProgress) {
        let clamped = max(0.0, min(1.0, progress.percentage))
        let pathIndex = scanTrackedPathOrderByID[trackedPath.id] ?? 0

        scanFilesScannedByPathID[trackedPath.id] = progress.foldersScanned

        let completedFileCount = scanFilesScannedByPathID.reduce(into: 0) { total, entry in
            guard let otherPathIndex = scanTrackedPathOrderByID[entry.key], otherPathIndex < pathIndex else { return }
            total += entry.value
        }

        filesScanned = completedFileCount + progress.foldersScanned

        if scanTrackedPathCount > 1 {
            let aggregateProgress = (Double(pathIndex) + clamped) / Double(scanTrackedPathCount)
            scanProgressPercentage = aggregateProgress >= 1.0 ? 0.99 : aggregateProgress
            scanEstimatedTotalFiles = max(
                filesScanned,
                completedFileCount + max(progress.totalFiles, progress.foldersScanned)
            )
            hasReliableScanProgressEstimate = true
        } else {
            scanProgressPercentage = clamped >= 1.0 ? 0.99 : clamped
            scanEstimatedTotalFiles = max(progress.totalFiles, progress.foldersScanned)
            hasReliableScanProgressEstimate = progress.hasReliableEstimate
        }

        scanCurrentPath = progress.currentPath

        let rootPath = trackedPath.url.path
        let displayPath = displayPath(for: progress.currentPath, rootPath: rootPath)
        scanCurrentPathDisplay = displayPath
        scanProgress = "Scanning \(displayPath)"

        // Live category fill-in: merge partial totals from foreground scans into the aggregate.
        // Background scans keep the last complete inventory visible.
        if shouldApplyPartialScanInventory,
           let partialTotals = progress.categoryTotals,
           !partialTotals.isEmpty {
            applyPartialCategoryTotals(from: trackedPath, totals: partialTotals)
        }
    }

    /// Merges partial category totals arriving from an in-progress scan into `allCategories`
    /// so the user sees categories appearing and growing live during the scan.
    ///
    /// - Parameters:
    ///   - trackedPath: The path whose scan produced these partial totals.
    ///   - totals: Partial `[GrowthCategory: Int64]` accumulated so far by ScanService.
    func applyPartialCategoryTotals(from trackedPath: TrackedPath, totals: [GrowthCategory: Int64]) {
        Logger.progress.info("applyPartial: path=\(trackedPath.id) categories=\(totals.count)")
        // Progress totals are cumulative per tracked path. Store the latest totals
        // for that path and then sum across all active tracked paths.
        partialScanCategoryTotalsByPathID[trackedPath.id] = totals

        var aggregateTotals: [GrowthCategory: Int64] = [:]
        for perPathTotals in partialScanCategoryTotalsByPathID.values {
            for (category, bytes) in perPathTotals where bytes > 0 {
                aggregateTotals[category, default: 0] += bytes
            }
        }

        // Convert partial totals to CategoryInventoryItem (no growth trend during scan)
        // and push to allCategories so views see them live.
        let liveCategories = aggregateTotals
            .filter { $0.value > 0 }
            .map { category, bytes in
                CategoryInventoryItem(
                    category: category,
                    currentSizeBytes: bytes,
                    recentGrowthStory: nil
                )
            }
            .sorted(by: Self.inventorySortsBefore)

        // Only update if there's actual data — avoids a flash of empty categories.
        guard !liveCategories.isEmpty else { return }

        // During scan, replace ALL in-memory categories with partial data.
        // No separate growing/stable split needed — partials never have growth stories.
        allCategories = liveCategories
        Logger.progress.info("applyPartial done: categories=\(liveCategories.count)")
    }

    private func preferredTrackedPath(from paths: [TrackedPath]? = nil) -> TrackedPath? {
        let candidates = effectiveTrackedPaths(from: paths ?? SettingsStore.shared.enabledTrackedPaths)
        guard !candidates.isEmpty else { return nil }

        return candidates.max { lhs, rhs in
            trackedPathPriority(lhs) < trackedPathPriority(rhs)
        }
    }

    private func trackedPathPriority(_ path: TrackedPath) -> Int {
        let pathDepth = path.url.standardizedFileURL.pathComponents.count
        let isMainBasePath = path.id == ScanPathPreset.mainBasePathID

        if isMainBasePath {
            return pathDepth
        }

        return 10_000 + pathDepth
    }

    private func effectiveTrackedPaths(from paths: [TrackedPath]) -> [TrackedPath] {
        let sorted = paths.sorted {
            let lhs = $0.url.standardizedFileURL.path
            let rhs = $1.url.standardizedFileURL.path
            if lhs.count == rhs.count {
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            }
            return lhs.count < rhs.count
        }

        var effective: [TrackedPath] = []
        for path in sorted {
            let candidate = path.url.standardizedFileURL.path
            let isCovered = effective.contains { existing in
                let root = existing.url.standardizedFileURL.path
                return candidate == root || candidate.hasPrefix(root == "/" ? "/" : root + "/")
            }

            if !isCovered {
                effective.append(path)
            }
        }

        return effective
    }

    /// Watching an ancestor-of-home scope like `/` in realtime is a noise/CPU
    /// firehose (`/System`, `/private/var`, …), which is why whole-drive scope
    /// historically got *no* realtime tracking and silently looked "stable".
    /// Since essentially all user-driven growth lives under `~`, we instead clamp
    /// such broad scopes down to the home directory:
    ///   - inside home              → watch the path itself
    ///   - ancestor of home (`/`)   → clamp up to home
    ///   - disjoint bounded scope   → watch as-is (explicit choice: ext. volume,
    ///     `/Library`, a temp dir — realistic and not a firehose)
    private func realtimeWatchURLs(for trackedPaths: [TrackedPath]) -> [URL] {
        Self.clampWatchURLs(
            for: trackedPaths.map(\.url),
            home: URL(fileURLWithPath: NSHomeDirectory())
        )
    }

    /// Pure home-clamping transform behind `realtimeWatchURLs`. Injectable `home`
    /// keeps it deterministically testable.
    nonisolated static func clampWatchURLs(for trackedURLs: [URL], home: URL) -> [URL] {
        let clamped: [URL] = trackedURLs.map { candidate in
            let standardized = candidate.standardizedFileURL
            // Ancestor of home (and not inside it) → clamp down to home so we get
            // realtime coverage of the meaningful portion without the system firehose.
            if !pathIsContained(standardized, within: home),
               pathIsContained(home, within: standardized) {
                return home.standardizedFileURL
            }
            // Inside home, or a disjoint bounded scope → watch as-is.
            return standardized
        }
        return dedupedWatchRoots(clamped)
    }

    /// True when `inner` is `outer` or nested beneath it.
    nonisolated static func pathIsContained(_ inner: URL, within outer: URL) -> Bool {
        let innerPath = inner.standardizedFileURL.path
        let outerPath = outer.standardizedFileURL.path
        if innerPath == outerPath { return true }
        let prefix = outerPath == "/" ? "/" : outerPath + "/"
        return innerPath.hasPrefix(prefix)
    }

    /// Removes exact duplicates and any root nested under another root in the set,
    /// so we never start overlapping FSEvents streams.
    nonisolated static func dedupedWatchRoots(_ urls: [URL]) -> [URL] {
        var roots: [URL] = []
        for url in urls {
            let standardized = url.standardizedFileURL
            if roots.contains(where: { pathIsContained(standardized, within: $0) }) {
                continue   // already covered by an ancestor already in the set
            }
            roots.removeAll { pathIsContained($0, within: standardized) }
            roots.append(standardized)
        }
        return roots
    }

    var isLoading = false {
        didSet { updateMenuBarActivityEffect() }
    }
    var isAutoScanning = false { // Visual feedback for background scans
        didSet { updateMenuBarActivityEffect() }
    }
    var errorMessage: String?
    var noBaseline = false
    @ObservationIgnored private(set) var isDatabaseOpening = false

    var scanProgress: String = ""
    var scanCurrentPath: String = ""
    var scanCurrentPathDisplay: String = ""
    var filesScanned: Int = 0
    var scanEstimatedTotalFiles: Int = 0
    var hasReliableScanProgressEstimate = false

    /// Partial category totals accumulated across all currently-scanning paths.
    /// Updated live every ~2 seconds during scan so the UI can show categories filling in.
    /// Reset to empty when a scan starts or finishes.
    private var partialScanCategoryTotalsByPathID: [UUID: [GrowthCategory: Int64]] = [:]

    var isAnalyzingChanges: Bool = false {
        didSet { updateMenuBarActivityEffect() }
    }
    var isCleaningUp: Bool = false {
        didSet { updateMenuBarActivityEffect() }
    }
    // Percentage progress (0.0-1.0) for progress bar (ISS-033)
    var scanProgressPercentage: Double = 0.0

    // Scan timing for minimum display duration
    private var scanStartTime: Date?
    private let minimumDisplayDuration: TimeInterval = 0.8 // 800ms

    // Disk space state
    var totalBytes: Int64 = 0
    var usedBytes: Int64 = 0
    var freeBytes: Int64 = 0

    // Cache for disk space updates (avoid excessive disk checks)
    private var lastFreeSpaceUpdate: Date?

    // Continuous update timer for GB meter (ISS-042)
    // Cleanup only: these are invalidated/cancelled during deinit without touching UI state.
    @ObservationIgnored
    nonisolated(unsafe) private var updateTimer: Timer?
    @ObservationIgnored
    nonisolated(unsafe) private var activityPulseTimer: Timer?
    private var pulseAtLowAlpha = false

    // Event-driven lightweight scan automation
    @ObservationIgnored
    nonisolated(unsafe) private var fileEventsWatcher: FSEventsWatcher?
    private(set) var watchedPaths: [String] = []

    /// Rolling diagnostics recorder — surfaces sustained FSEvents/refresh churn
    /// and CPU that the "constant CPU" alpha report points at. Appends periodic
    /// summaries to `~/Library/Logs/Prunr/diagnostics.log`; the tester can hand us
    /// that file from Settings → Feedback → Show Diagnostics Report.
    @ObservationIgnored
    private let perfMeter = DiagnosticsReporter.shared

    /// Whether growth can actually be detected for the current scope.
    /// False only when a baseline exists but nothing is watched in realtime AND
    /// periodic reconciliation is gated off (e.g. whole-drive `/` scope without
    /// Full Disk Access) — the case that silently looks "stable" when it's broken.
    var isGrowthTrackingActive: Bool {
        if noBaseline { return true }                       // no growth to track yet
        if !watchedPaths.isEmpty { return true }            // realtime FSEvents watching
        if isPermissionConfirmedForProtectedTraversal { return true } // periodic reconciliation
        return false
    }

    @ObservationIgnored
    nonisolated(unsafe) private var recentChangeTask: Task<Void, Never>?
    private(set) var recentChangeTaskGeneration = 0
    private var scheduledRecentChangeRefreshAt: Date?
    private(set) var recentChangeRefreshScheduleCount = 0
    private(set) var recentChangeRefreshExecutionCount = 0
    private(set) var recentChangeRefreshRescheduleCount = 0
    @ObservationIgnored
    nonisolated(unsafe) private var reconciliationBackstopTask: Task<Void, Never>?
    @ObservationIgnored
    nonisolated(unsafe) private var deferredAutoCleanupTask: Task<Void, Never>?
    @ObservationIgnored
    private(set) var queryPlannerOptimizationTask: Task<Void, Never>?
    private(set) var isInventoryRefreshInProgress = false
    private var pendingRecentChangePaths: Set<URL> = []

    /// A full scan the list still needs, because something changed on disk that
    /// the watcher could not hand over path by path. The whole rule:
    /// - Owed: `oweFullScan` notes it. Ordinary changes are still applied.
    /// - Running: every full scan takes the debt and the queued paths when it
    ///   starts, because it reads both from disk. What arrives later counts anew.
    /// - Done: nothing is left. Failed or stopped: both are put back.
    /// `fullScanWait` alone decides when the next full scan may start by itself.
    /// The Refresh button does not wait.
    struct FullScanDebt: Equatable {
        var reason: String
        /// The list is complete up to here; later changes may be missing.
        var since: Date
        /// Nobody watched for a while: Prunr was not running, or the folder was gone.
        var watcherWasBlind = false
        /// Set when a scan covered every folder except these.
        var onlyPathIDs: Set<UUID>?

        func merged(with other: FullScanDebt) -> FullScanDebt {
            var paths: Set<UUID>?
            if let mine = onlyPathIDs, let theirs = other.onlyPathIDs {
                paths = mine.union(theirs)
            }
            return FullScanDebt(
                reason: other.reason,
                since: min(since, other.since),
                watcherWasBlind: watcherWasBlind || other.watcherWasBlind,
                onlyPathIDs: paths
            )
        }
    }

    private(set) var fullScanDebt: FullScanDebt?
    @ObservationIgnored
    nonisolated(unsafe) private var owedFullScanTask: Task<Void, Never>?
    private var owedFullScanAt: Date?
    var needsAuthoritativeReconciliation: Bool { fullScanDebt != nil }
    var pendingDirtyReason: String? { fullScanDebt?.reason }
    var failedScanRetryPathIDs: Set<UUID>? { fullScanDebt?.onlyPathIDs }

    /// Folders a burst created, moved or removed, and since when the list may
    /// lack their changes. They are read whole, which costs far less than a full scan.
    private(set) var changedFolders: [String: Date] = [:]
    /// Read by tests.
    private(set) var folderReadDelay: TimeInterval?
    @ObservationIgnored
    nonisolated(unsafe) private var folderReadTask: Task<Void, Never>?
    private var lastFolderRead: (endedAt: Date, duration: TimeInterval)?
    /// The last batch that was too big to list path by path.
    private var lastBurstAt: Date?

    /// The list may lack changes made after this. Nil when it is complete.
    private var incompleteSince: Date? {
        [fullScanDebt?.since, changedFolders.values.min()].compactMap { $0 }.min()
    }

    /// Tracked folders that are not on disk right now, and since when.
    private var missingFolders: [UUID: (path: String, since: Date)] = [:]
    private var isCheckingMissingFolders = false

    enum FullScanProblem: Equatable {
        case folderMissing(path: String)
        /// The scan itself was refused, so access is the cure.
        case accessDenied
        case scanFailed
    }

    /// Why the list cannot be checked against the disk. One failed scan alone,
    /// for example around sleep, is retried without telling the user.
    var fullScanProblem: FullScanProblem? {
        if noBaseline { return nil }
        if let path = missingFolders.values.map(\.path).min() { return .folderMissing(path: path) }
        guard consecutiveFailedFullScans >= 2 else { return nil }
        return wasLastFullScanRefused ? .accessDenied : .scanFailed
    }

    private(set) var lastFullScanCompletedAt: Date?
    private var lastFullScanAttemptAt: Date?
    private var lastFailedPathRetryAt: Date?
    private(set) var consecutiveFailedFullScans = 0
    private var wasLastFullScanRefused = false
    private(set) var lastAutomaticScanAt: Date?
    var lastDetectedChangeAt: Date?
    private(set) var lastManualRefreshAt: Date?

    /// When the shown data was last brought up to date: a scan, a watcher
    /// refresh or a manual refresh, whichever came last. Never later than the
    /// moment from which the list may lack changes.
    var updatedAt: Date? {
        guard let latest = [lastAutomaticScanAt, lastDetectedChangeAt, lastManualRefreshAt].compactMap({ $0 }).max() else {
            return nil
        }
        return min(latest, incompleteSince ?? latest)
    }
    private var isUnderDiskPressure = false
    private var lastFileEventAt: Date?
    var hasPendingRecentChanges = false
    var isProcessingRecentChanges = false
    /// Tracks how many consecutive dirty-root reconciliations have fired without
    /// a clean window between them. Used to back off the delay between refreshes.
    private var dirtyRootConsecutiveCount = 0
    private(set) var lastScheduledRecentChangeRefreshDelay: TimeInterval?
    private static let reconciliationBusyRetryDelay: TimeInterval = 5 * 60
    /// True only when the user explicitly tapped the "Check Growth" button.
    var isCheckingGrowth = false {
        didSet { updateMenuBarActivityEffect() }
    }
    var isAcceptingGrowth = false
    var lastAcceptedGrowthAt: Date? = nil
    private var suppressGrowthIndicators = false
    private var shouldApplyPartialScanInventory = false

    // MARK: - Scan Progress AsyncStream

    /// Events delivered from scan progress callbacks via AsyncStream for ordered processing.
    private enum ScanProgressEvent {
        case progress(trackedPath: TrackedPath, progress: ScanService.ScanProgress)
        case scanCompleted
    }

    @ObservationIgnored
    private var progressContinuation: AsyncStream<ScanProgressEvent>.Continuation?
    @ObservationIgnored
    private var progressStream: AsyncStream<ScanProgressEvent>?
    @ObservationIgnored
    private var progressConsumerTask: Task<Void, Never>?

    private func setupProgressStream() {
        let (stream, continuation) = AsyncStream<ScanProgressEvent>.makeStream()
        progressStream = stream
        progressContinuation = continuation
        progressConsumerTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self else { return }
                switch event {
                case .progress(let trackedPath, let progress):
                    self.applyAggregateScanProgress(for: trackedPath, progress: progress)
                case .scanCompleted:
                    break
                }
            }
        }
    }

    private func teardownProgressStream() {
        progressContinuation?.finish()
        progressContinuation = nil
        progressConsumerTask?.cancel()
        progressConsumerTask = nil
        progressStream = nil
    }

    // Silent background reconciliation
    private(set) var isReconciling = false
    private(set) var isScopeChangeInProgress = false
    @ObservationIgnored
    nonisolated(unsafe) private var reconciliationTask: Task<Void, Never>?
    var lastScanStatusText: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full

        if isCheckingGrowth {
            return "Checking for changes…"
        }

        if hasPendingRecentChanges {
            return "Changes detected"
        }

        if let lastChangeAt = lastDetectedChangeAt {
            let relative = formatter.localizedString(for: lastChangeAt, relativeTo: Date())
            return "Last update: \(relative)"
        }

        guard let lastScanAt = lastAutomaticScanAt else {
            return "Last update: never"
        }

        let relative = formatter.localizedString(for: lastScanAt, relativeTo: Date())
        return "No changes (scanned \(relative))"
    }

    private let normalRecentChangeDebounce: TimeInterval = 1.5
    private let pressureRecentChangeDebounce: TimeInterval = 0.75

    static var shared: MenuBarManager?

    // MARK: - Init

    override init() {
        super.init()
        Self.shared = self
        setupMenuBar()
        setupContextMenu()
        dismissedUpdateBannerToken = UserDefaults.standard.string(
            forKey: Self.dismissedUpdateBannerTokenKey
        )
        updateFreeSpace()

        // Start continuous updates (ISS-042)
        startRealtimeUpdates()

        // Begin rolling CPU/activity diagnostics (written to the on-disk log).
        perfMeter.start()
    }

    /// Supplies stable, privacy-safe content for the marketing screenshot renderer.
    /// This never touches the user's database or tracked paths.
    func applyScreenshotPreviewContent() {
        let now = MarketingSample.now
        let baselineDate = MarketingSample.watchingSince

        allCategories = MarketingSample.categories(endedAt: now)
        changeFeed = .loaded(MarketingSample.feed)
        totalBytes = MarketingSample.totalBytes
        freeBytes = MarketingSample.freeBytes
        usedBytes = totalBytes - freeBytes
        growthBaselineDate = baselineDate
        noBaseline = false
        isPermissionConfirmedForProtectedTraversal = true
        watchedPaths = ["screenshot-preview"]
        isLoading = false
        isAutoScanning = false
        isCheckingGrowth = false
        hasPendingRecentChanges = false
        runtimeBlockedLocations = []
    }

    /// Captures current app state, appends a fresh diagnostics snapshot to the
    /// log file, and reveals it in Finder so the tester can send it over.
    /// Returns the log file URL (nil if writing failed).
    @discardableResult
    func generateDiagnosticsReport() -> URL? {
        generateDiagnosticsReport(revealInFinder: true)
    }

    @discardableResult
    private func generateDiagnosticsReport(revealInFinder: Bool) -> URL? {
        perfMeter.generateReport(context: makeDiagnosticsContext(), revealInFinder: revealInFinder)
    }

    func makeDiagnosticsContext() -> DiagnosticsAppContext {
        DiagnosticsAppContext(
            scopePathCount: SettingsStore.shared.enabledTrackedPaths.count,
            enabledPathCount: enabledPathCount,
            watchedPathCount: watchedPaths.count,
            protectedTraversalConfirmed: isPermissionConfirmedForProtectedTraversal,
            usedBytes: usedBytes,
            totalBytes: totalBytes,
            freeBytes: freeBytes,
            categoryCount: allCategories.count,
            growingCount: changedCategories.count,
            stableCount: allCategories.count - changedCategories.count,
            fullScanRunning: isLoading || isAutoScanning || isReconciling,
            pendingRecentChanges: hasPendingRecentChanges,
            pendingRecentChangePathCount: pendingRecentChangePaths.count,
            pendingRecentChangeRequiresFullRefresh: fullScanDebt != nil,
            pendingDirtyReason: pendingDirtyReason,
            needsAuthoritativeReconciliation: needsAuthoritativeReconciliation,
            isProcessingRecentChanges: isProcessingRecentChanges,
            dirtyRefreshScheduled: owedFullScanTask != nil,
            dirtyRootConsecutiveCount: dirtyRootConsecutiveCount,
            scheduledRecentChangeRefreshDelay: lastScheduledRecentChangeRefreshDelay,
            scheduledRecentChangeRefreshAt: scheduledRecentChangeRefreshAt ?? owedFullScanAt,
            lastFileEventAt: lastFileEventAt,
            recentChangeRefreshScheduleCount: recentChangeRefreshScheduleCount,
            recentChangeRefreshExecutionCount: recentChangeRefreshExecutionCount,
            recentChangeRefreshRescheduleCount: recentChangeRefreshRescheduleCount,
            noBaseline: noBaseline,
            lastFullScanCompletedAt: lastFullScanCompletedAt
        )
    }

    func prepareDiagnosticsAttachment() -> Data? {
        guard generateDiagnosticsReport(revealInFinder: false) != nil else { return nil }
        return perfMeter.attachmentData()
    }

    private func setupMenuBar() {
        // Create status item in menu bar
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            button.title = "Prunr"
            button.action = #selector(handleButtonClick)
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.alphaValue = 1.0
        }

        // Panel starts with a placeholder; NSHostingView<MenuBarView> is installed
        // lazily on first show and kept installed across ordinary hide/close so
        // SwiftUI @State and drilldown caches survive reopen.
        let placeholder = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 480))
        panel = DropdownPanel(contentView: placeholder) { [weak self] in
            self?.isPopoverShown = false
            self?.panelAutoCloseSuspensionCount = 0
            self?.panel?.closesOnResignKey = true
        }
    }

    private func setupContextMenu() {
        let menu = NSMenu()

        // Open Scan Folder in Finder
        let openScanPathItem = NSMenuItem(
            title: "Open Scan Folder in Finder",
            action: #selector(openScanPathInFinder),
            keyEquivalent: ""
        )
        openScanPathItem.target = self
        menu.addItem(openScanPathItem)

        menu.addItem(NSMenuItem.separator())

        // Settings...
        let settingsItem = NSMenuItem(
            title: "Settings...",
            action: #selector(openSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        let feedbackItem = NSMenuItem(
            title: "Send Feedback…",
            action: #selector(openFeedback),
            keyEquivalent: ""
        )
        feedbackItem.target = self
        menu.addItem(feedbackItem)

        let checkForUpdatesItem = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(checkForUpdates),
            keyEquivalent: ""
        )
        checkForUpdatesItem.target = self
        menu.addItem(checkForUpdatesItem)
        checkForUpdatesMenuItem = checkForUpdatesItem

        menu.addItem(NSMenuItem.separator())

        // Quit Prunr
        let quitItem = NSMenuItem(
            title: "Quit Prunr",
            action: #selector(quit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        contextMenu = menu
    }

    @objc private func handleButtonClick() {
        let now = Date()

        // Debounce rapid clicks to prevent double-click issues (ISS-013)
        // Check this FIRST before any event handling to catch all rapid clicks
        if let lastClick = lastClickTimestamp,
           now.timeIntervalSince(lastClick) < clickDebounceInterval {
            return
        }
        lastClickTimestamp = now

        // The action is called for both left and right mouse up
        // We need to determine which type of click occurred
        if let event = NSApp.currentEvent {
            // Right-click shows menu, left-click shows popover
            if event.type == .rightMouseUp {
                showContextMenu()
                return
            }
        }

        // Default to showing popover for left-click or when event is unavailable
        togglePopover()
    }

    private func showContextMenu() {
        guard let menu = contextMenu, let button = statusItem?.button else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height), in: button)
    }

    @objc private func openScanPathInFinder() {
        let urls = SettingsStore.shared.enabledTrackedPaths.map { $0.url }
        guard !urls.isEmpty else { return }
        for url in urls {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func openSettings() {
        guard !isDatabaseOpening else { return }
        // Close popover if open (keep hosting view installed across settings transitions)
        if let panel = panel, panel.isVisible {
            panel.orderOut(nil)
            isPopoverShown = false
        }

        // Open the settings window on demand. We avoid SwiftUI's Settings scene
        // (it creates hosting views that drive idle CA layout passes — bug #9);
        // SettingsWindowController builds a pure-AppKit window whose tab bar is a
        // native NSToolbar. We're already on the main thread (@MainActor).
        SettingsWindowController.shared.show()
    }

    @objc private func openFeedback() {
        guard !isDatabaseOpening else { return }
        SettingsWindowController.shared.showFeedback()
    }

    struct UpdaterSettings {
        let automaticallyChecks: () -> Bool
        let setAutomaticallyChecks: (Bool) -> Void
    }

    var automaticallyChecksForUpdates: Bool {
        get { updaterSettings?.automaticallyChecks() ?? false }
        set { updaterSettings?.setAutomaticallyChecks(newValue) }
    }

    var lastUpdateCheckDate: Date? {
        UserDefaults.standard.object(forKey: Self.sparkleLastCheckTimeKey) as? Date
    }

    func configureUpdater(
        checkForUpdates: @escaping (Any?) -> Void,
        checkForUpdatesInBackground: (() -> Void)? = nil,
        settings: UpdaterSettings? = nil
    ) {
        checkForUpdatesHandler = checkForUpdates
        checkForUpdatesInBackgroundHandler = checkForUpdatesInBackground
        updaterSettings = settings
        isUpdaterAvailable = true
        checkForUpdatesMenuItem?.isEnabled = true
        notifyUpdateNotAvailable()
    }

    func disableUpdater() {
        checkForUpdatesHandler = nil
        checkForUpdatesInBackgroundHandler = nil
        updaterSettings = nil
        isUpdaterAvailable = false
        isUpdateAvailable = false
        availableUpdateShortVersion = nil
        checkForUpdatesMenuItem?.isEnabled = false
    }

    func notifyUpdateAvailable(shortVersion: String, buildVersion: String) {
        guard !isAlreadyOnOrNewerThanUpdate(shortVersion: shortVersion, buildVersion: buildVersion) else {
            notifyUpdateNotAvailable()
            return
        }
        availableUpdateShortVersion = shortVersion
        availableUpdateBuildVersion = buildVersion
        isUpdateAvailable = true
    }

    func notifyUpdateNotAvailable() {
        isUpdateAvailable = false
        availableUpdateShortVersion = nil
        availableUpdateBuildVersion = nil
        dismissedUpdateBannerToken = nil
        UserDefaults.standard.removeObject(forKey: Self.dismissedUpdateBannerTokenKey)
    }

    private func isAlreadyOnOrNewerThanUpdate(shortVersion: String, buildVersion: String) -> Bool {
        let currentShort = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let currentBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""

        guard currentShort == shortVersion else { return false }

        guard let offeredBuild = Int(buildVersion), let installedBuild = Int(currentBuild) else {
            return true
        }
        return installedBuild >= offeredBuild
    }

    func dismissUpdateBanner() {
        guard let shortVersion = availableUpdateShortVersion,
              let buildVersion = availableUpdateBuildVersion else { return }
        let token = updateBannerToken(shortVersion: shortVersion, buildVersion: buildVersion)
        dismissedUpdateBannerToken = token
        UserDefaults.standard.set(token, forKey: Self.dismissedUpdateBannerTokenKey)
    }

    private func updateBannerToken(shortVersion: String, buildVersion: String) -> String {
        "\(shortVersion)|\(buildVersion)"
    }

    @objc func checkForUpdates() {
        guard let checkForUpdatesHandler else { return }

        if let panel, panel.isVisible {
            closePopover()
        }

        NSApp.activate(ignoringOtherApps: true)
        checkForUpdatesHandler(statusItem?.button)
    }

    @objc private func resetBaseline() {
        guard confirmDeleteAllSnapshots() else { return }
        Task { await performReset() }
    }

    /// Public method to reset baseline (called by View)
    func performReset() async {
        defer { endScopeChange() }
        guard await quiesceScansForScopeChange() else {
            Self.logger.error("Baseline reset skipped: scans did not stop in time")
            return
        }
        do {
            try await baselineService.resetBaseline()
            await refreshAfterBaselineReset()
        } catch {
            Self.logger.error("Failed to reset baseline: \(error.localizedDescription, privacy: .public)")
        }
    }

    func clearHistory() async {
        do {
            try await baselineService.clearHistory()
        } catch {
            Self.logger.error("Failed to clear history: \(error.localizedDescription, privacy: .public)")
            return
        }
        await loadInventoryFromLatestSnapshot()
        await refreshChangeFeed()
    }

    /// Applies scope changes that require deleting existing snapshots, then refreshes
    /// all visible menu-bar state so the popover reflects the new scope immediately.
    func applyScopeChanges() async throws {
        defer { endScopeChange() }
        guard await quiesceScansForScopeChange() else {
            throw ScopeChangeError.scansDidNotStop
        }
        try await baselineService.resetBaseline()
        await DatabaseCleanupService.shared.performAutoCleanup()
        await refreshAfterBaselineReset()
        configureFileWatcherIfNeeded()
    }

    enum ScopeChangeError: LocalizedError {
        case scansDidNotStop

        var errorDescription: String? {
            "Running scans did not stop in time. Try again in a moment."
        }
    }

    static let scanQuiesceTimeout: Duration = .seconds(10)

    @discardableResult
    func quiesceScansForScopeChange(timeout: Duration = MenuBarManager.scanQuiesceTimeout) async -> Bool {
        isScopeChangeInProgress = true
        cancelScheduledRefreshes()
        reconciliationTask?.cancel()
        await ScanService.shared.cancelScan()
        await recentChangeService.cancelFolderReads()
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while isLoading || isAutoScanning || isReconciling || isProcessingRecentChanges || isInventoryRefreshInProgress {
            guard !Task.isCancelled else { return false }
            guard ContinuousClock.now < deadline else {
                Self.logger.error("Timed out waiting for scans to stop before scope change")
                return false
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    /// Picks waiting work up again when the scope change did not go through.
    private func endScopeChange() {
        isScopeChangeInProgress = false
        schedulePendingRecentChangeRefresh()
    }

    private func refreshAfterBaselineReset() async {
        clearInventoryState()
        errorMessage = nil
        dropOwedWork()
        missingFolders = [:]
        lastDetectedChangeAt = nil
        lastManualRefreshAt = nil
        lastAutomaticScanAt = nil
        updateMonitoredPathName()
        updateFreeSpace()
        await checkBaseline()
    }

    private func confirmDeleteAllSnapshots() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Delete all snapshots?"
        alert.informativeText = "This removes all scan history. This cannot be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func displayPath(for scannedPath: String, rootPath: String) -> String {
        let standardizedRoot = URL(fileURLWithPath: rootPath).standardizedFileURL.path
        let standardizedScannedPath = URL(fileURLWithPath: scannedPath).standardizedFileURL.path

        if standardizedScannedPath == standardizedRoot {
            return "."
        }

        let rootPrefix = standardizedRoot.hasSuffix("/") ? standardizedRoot : standardizedRoot + "/"
        if standardizedScannedPath.hasPrefix(rootPrefix) {
            let relativePath = String(standardizedScannedPath.dropFirst(rootPrefix.count))
            return relativePath.isEmpty ? "." : "./\(relativePath)"
        }

        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        if standardizedScannedPath.hasPrefix(homePath) {
            return "~" + String(standardizedScannedPath.dropFirst(homePath.count))
        }

        return standardizedScannedPath
    }

    private func createBaselines(
        for trackedPaths: [TrackedPath],
        isFailedPathRetry: Bool = false,
        priority: TaskPriority? = nil,
        progressCallback: @escaping (TrackedPath, ScanService.ScanProgress) -> Void
    ) async throws -> [UUID: Snapshot] {
        // `effectiveTrackedPaths` already deduplicates nested paths, so all paths in
        // `trackedPaths` are independent (no path is a subpath of another). Each gets
        // its own snapshot, so there are no DB write conflicts — safe to scan in parallel.
        if isFailedPathRetry {
            lastFailedPathRetryAt = Date()
        } else {
            recordFullScanAttempt()
        }
        let skipLog = ScanSkipLog()
        // Time asleep is no work.
        let clock = SuspendingClock()
        let startedAt = clock.now

        do {
            let snapshotsByPath: [UUID: Snapshot]
            if trackedPaths.count <= 1 {
                // Single path: run inline (no task group overhead)
                var snapshots: [UUID: Snapshot] = [:]
                if let trackedPath = trackedPaths.first {
                    scanProgress = "Scanning \(trackedPath.displayName)..."
                    scanCurrentPath = trackedPath.url.path
                    scanCurrentPathDisplay = "."
                    let snapshot = try await baselineService.createBaseline(
                        trackedPath: trackedPath,
                        skipLog: skipLog,
                        priority: priority,
                        progress: { progress in progressCallback(trackedPath, progress) }
                    )
                    snapshots[trackedPath.id] = snapshot
                }
                snapshotsByPath = snapshots
            } else {
                // Multiple independent paths: scan concurrently via TaskGroup.
                // Cancellation cancels the group; any other per-path failure is kept
                // so the remaining paths still get their snapshots.
                let outcomes = try await withThrowingTaskGroup(of: (TrackedPath, Result<Snapshot, Error>).self) { group in
                    for trackedPath in trackedPaths {
                        let capturedPath = trackedPath
                        group.addTask {
                            do {
                                let snapshot = try await self.baselineService.createBaseline(
                                    trackedPath: capturedPath,
                                    skipLog: skipLog,
                                    priority: priority,
                                    progress: { progress in progressCallback(capturedPath, progress) }
                                )
                                return (capturedPath, .success(snapshot))
                            } catch {
                                if self.isScanCancellation(error) { throw error }
                                return (capturedPath, .failure(error))
                            }
                        }
                    }

                    var outcomes: [(TrackedPath, Result<Snapshot, Error>)] = []
                    for try await outcome in group {
                        outcomes.append(outcome)
                    }
                    return outcomes
                }

                var snapshots: [UUID: Snapshot] = [:]
                var firstFailure: Error?
                var failedPathIDs: Set<UUID> = []
                for (trackedPath, outcome) in outcomes {
                    switch outcome {
                    case .success(let snapshot):
                        snapshots[trackedPath.id] = snapshot
                    case .failure(let error):
                        firstFailure = firstFailure ?? error
                        failedPathIDs.insert(trackedPath.id)
                        Self.logger.error(
                            "Scan failed for \(trackedPath.displayName, privacy: .public): \(error.localizedDescription, privacy: .public)"
                        )
                    }
                }
                if snapshots.isEmpty, let firstFailure {
                    throw firstFailure
                }
                if firstFailure != nil {
                    oweFullScan(FullScanDebt(reason: "folder-scan-failed", since: Date(), onlyPathIDs: failedPathIDs))
                }
                snapshotsByPath = snapshots
            }

            recordScanDuration(startedAt.duration(to: clock.now), isComplete: !isFailedPathRetry)
            if !isFailedPathRetry {
                recordFullScanSuccess()
                runtimeBlockedLocations = skipLog.locationLabels
            }
            return snapshotsByPath
        } catch {
            recordScanDuration(startedAt.duration(to: clock.now), isComplete: false)
            if !isScanCancellation(error) {
                if !isFailedPathRetry {
                    recordFullScanFailure(error)
                }
            } else {
                recordFullScanCancellation()
            }
            throw error
        }
    }

    // MARK: - Scan & Growth Logic (Moved from ViewModel)

    // Properties are now synthesized by @Observable macro at class level
    // and initialized above.

    /// Loads inventory data with growth trends for the preferred enabled tracked path
    @discardableResult
    func loadInventory(isAutomatic: Bool = false, trackedPathsOverride: [TrackedPath]? = nil) async -> Bool {
        // Prefer the most specific enabled tracked path to avoid scanning huge umbrella roots.
        let enabledPaths = effectiveTrackedPaths(from: trackedPathsOverride ?? SettingsStore.shared.enabledTrackedPaths)
        guard let trackedPath = primaryTrackedPath(from: enabledPaths) else {
            errorMessage = "No paths enabled in Settings"
            return false
        }
        guard !isScopeChangeInProgress else { return false }
        guard beginInventoryRefresh() else { return false }
        defer { endInventoryRefresh() }

        let hadBaselineAtStart = !noBaseline

        let backgroundFullScanUI = isAutomatic
        if backgroundFullScanUI {
            isAutoScanning = true
        }
        defer {
            if backgroundFullScanUI {
                isAutoScanning = false
            }
        }

        isLoading = true
        errorMessage = nil
        runtimeBlockedLocations = []
        filesScanned = 0
        isAnalyzingChanges = false
        let takenWork = beginFullScan()
        scanProgress = "Scanning \(trackedPath.displayName)..."
        scanCurrentPath = trackedPath.url.path
        scanCurrentPathDisplay = "."
        prepareAggregateScanProgress(for: enabledPaths)
        // Start slightly above zero so the UI never appears stalled before the first callback lands.
        scanProgressPercentage = 0.03
        scanEstimatedTotalFiles = 0
        hasReliableScanProgressEstimate = false
        partialScanCategoryTotalsByPathID = [:] // Reset live-fill data for this scan session
        // A background scan after launch can start before the panel loaded its
        // sizes; the saved ones are better than a half-counted total.
        shouldApplyPartialScanInventory = !isAutomatic || (noBaseline && !hasDisplayableInventory)

        // Record scan start time for minimum display duration
        let startTime = Date()
        scanStartTime = startTime

        var wasCancelled = false
        var completedSuccessfully = false
        var completedSnapshotsByPath: [UUID: Snapshot] = [:]

        // Create progress callback using AsyncStream for ordered delivery
        setupProgressStream()
        let progressCallback: (TrackedPath, ScanService.ScanProgress) -> Void = { [weak self] trackedPath, progress in
            self?.progressContinuation?.yield(.progress(trackedPath: trackedPath, progress: progress))
        }

        do {
            await armFileWatcherBeforeFullScanIfNeeded(for: enabledPaths)

            // First, take a new snapshot
            completedSnapshotsByPath = try await Perf.measure(
                "full-scan",
                detail: "paths=\(enabledPaths.count) automatic=\(isAutomatic)"
            ) {
                try await createBaselines(
                    for: enabledPaths,
                    priority: isAutomatic ? .background : nil,
                    progressCallback: progressCallback
                )
            }

            // Briefly show real 100% only when scan is actually complete.
            scanProgressPercentage = 1.0
            hasReliableScanProgressEstimate = true
            scanProgress = "Finalizing scan..."
            try? await Task.sleep(for: .milliseconds(120))

            // Scanning is complete; now load inventory with trends
            isAnalyzingChanges = true
            scanProgress = "Analyzing inventory..."
            scanCurrentPath = ""
            scanCurrentPathDisplay = ""
            scanProgressPercentage = 1.0
            hasReliableScanProgressEstimate = true

            // Get inventory with growth trends
            let aggregation = await baselineService.getInventoryWithTrends(trackedPaths: enabledPaths)

            applyInventory(
                aggregation.inventory,
                snapshotIDsByPath: aggregation.latestSnapshotIdsByPath,
                baselineDate: aggregation.baselineSnapshotDate
            )
            await reloadDrilldownStore()
            noBaseline = false

            // Also compute disk accounting for free space tracking
            do {
                reconciliationResult = await baselineService.getDiskAccounting(
                    trackedPaths: enabledPaths,
                    primaryTrackedPath: trackedPath
                )
            }

            reconcileDrillDownSelection()
            scanProgress = ""
            scanCurrentPath = ""
            scanCurrentPathDisplay = ""
            completedSuccessfully = true
            configureFileWatcherIfNeeded()

            let snapshotTimestamp = aggregation.latestSnapshotDate ?? Date()
            if !changedCategories.isEmpty {
                lastDetectedChangeAt = snapshotTimestamp
            }

            // Refresh storage space after scan (ISS-042)
            updateFreeSpace()
        } catch {
            if let baselineError = error as? BaselineService.BaselineError,
               case .insufficientSnapshots = baselineError {
                noBaseline = false
                allCategories = []
                drilldownStore.clear()
                currentInventorySnapshotIDsByPath = [:]
                growthBaselineDate = nil
                reconciliationResult = nil
                reconcileDrillDownSelection()
            } else if let baselineError = error as? BaselineService.BaselineError,
               case .noBaseline = baselineError {
                noBaseline = true
                allCategories = []
                drilldownStore.clear()
                currentInventorySnapshotIDsByPath = [:]
                growthBaselineDate = nil
                reconciliationResult = nil
                reconcileDrillDownSelection()
            } else if let scanError = error as? ScanError, case .cancelled = scanError {
                scanProgress = "Cancelled"
                scanCurrentPath = ""
                scanCurrentPathDisplay = ""
                isAnalyzingChanges = false
                wasCancelled = true
                if !hadBaselineAtStart { noBaseline = true }
            } else if let scanError = error as? ScanError, case .permissionDenied(let path) = scanError {
                let label = URL(fileURLWithPath: path).lastPathComponent
                runtimeBlockedLocations = [label.isEmpty ? path : label]
                if !isAutomatic {
                    errorMessage = "Permission denied: \(path)"
                }
                if !hadBaselineAtStart { noBaseline = true }
            } else {
                Self.logger.error("Error loading inventory: \(error.localizedDescription, privacy: .public)")
                if !isAutomatic {
                    errorMessage = "Scan failed: \(error.localizedDescription)"
                }
                if !hadBaselineAtStart { noBaseline = true }
            }
        }

        // Calculate elapsed time
        let elapsed = Date().timeIntervalSince(startTime)

        // Apply minimum display duration (skip on cancellation, auto scans, or if stop was pressed)
        let shouldSkipDelay = wasCancelled || scanStartTime == nil
        if !shouldSkipDelay && !isAutomatic && elapsed < minimumDisplayDuration {
            let delay = minimumDisplayDuration - elapsed
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
        }

        if !completedSnapshotsByPath.isEmpty && !wasCancelled {
            await growthJournalService.prune(retentionDays: SettingsStore.shared.categoryHistoryRetentionDays)
            scheduleQueryPlannerOptimization()
            scheduleDeferredAutoCleanup()
        }

        let scanWallDuration = Date().timeIntervalSince(startTime)

        isLoading = false
        teardownProgressStream()
        scanProgress = ""
        scanCurrentPath = ""
        scanCurrentPathDisplay = ""
        resetAggregateScanProgress()
        scanProgressPercentage = 0.0
        scanEstimatedTotalFiles = 0
        hasReliableScanProgressEstimate = false
        filesScanned = 0
        isAnalyzingChanges = false
        scanStartTime = nil
        partialScanCategoryTotalsByPathID = [:] // Clear live-fill data after scan completes
        shouldApplyPartialScanInventory = false
        if completedSuccessfully, !wasCancelled {
            lastAutomaticScanAt = completedSnapshotsByPath.values.map(\.createdAt).max() ?? Date()
            SettingsStore.shared.applyAdaptiveFullScanIntervalIfNeeded(scanDuration: scanWallDuration)
        }
        if !wasCancelled {
            scheduleReconciliationBackstop()
        }

        // Also flushes any FSEvents that arrived during the scan
        endFullScan(takenWork, succeeded: completedSuccessfully)
        return completedSuccessfully
    }

    private var lastInventoryFromSnapshotLoadedAt: Date?

    /// Panel-open variant: trusts already-displayable inventory so opening the
    /// popover does not re-aggregate snapshots just because time passed.
    func loadInventoryFromLatestSnapshotIfStale() async {
        if presentationStale, !isInventoryRefreshInProgress {
            presentationStale = false
            await loadInventoryFromLatestSnapshot()
            return
        }
        if hasDisplayableInventory,
           lastInventoryFromSnapshotLoadedAt != nil,
           !currentInventorySnapshotIDsByPath.isEmpty {
            return
        }
        await loadInventoryFromLatestSnapshot()
    }

    func refreshPresentationOnOpen() async {
        await updateMissingFolders()
        guard presentationStale, !isInventoryRefreshInProgress else {
            await refreshChangeFeed()
            return
        }
        presentationStale = false
        await loadInventoryFromLatestSnapshot(refreshedAt: Date())
        scheduleDrilldownRefill()
    }

    func loadInventoryFromLatestSnapshot(refreshedAt: Date? = nil) async {
        guard beginInventoryRefresh() else { return }
        defer {
            endInventoryRefresh()
            lastInventoryFromSnapshotLoadedAt = Date()
            inventoryReloadCount += 1
        }

        let enabledPaths = effectiveTrackedPaths(from: SettingsStore.shared.enabledTrackedPaths)
        guard let trackedPath = primaryTrackedPath(from: enabledPaths) else {
            noBaseline = true
            clearInventoryState()
            lastAutomaticScanAt = nil
            updateMonitoredPathName()
            return
        }

        let aggregation = await Perf.measure("inventory-aggregation", detail: "paths=\(enabledPaths.count)") {
            await baselineService.getInventoryWithTrends(trackedPaths: enabledPaths)
        }
        guard aggregation.unavailableTrackedPathIDs.isEmpty else {
            let unavailableNames = enabledPaths
                .filter { aggregation.unavailableTrackedPathIDs.contains($0.id) }
                .map(\.displayName)
                .joined(separator: ", ")
            Self.logger.warning("Keeping visible inventory after incomplete refresh for: \(unavailableNames, privacy: .public)")
            return
        }
        guard !aggregation.latestSnapshotIdsByPath.isEmpty else {
            noBaseline = true
            clearInventoryState()
            lastAutomaticScanAt = nil
            updateMonitoredPathName()
            return
        }

        noBaseline = false
        lastAutomaticScanAt = refreshedAt ?? aggregation.latestSnapshotDate
        errorMessage = nil
        applyInventory(
            aggregation.inventory,
            snapshotIDsByPath: aggregation.latestSnapshotIdsByPath,
            baselineDate: aggregation.baselineSnapshotDate
        )
        await reloadDrilldownStore()

        reconciliationResult = await Perf.measure("disk-accounting") {
            await baselineService.getDiskAccounting(
                trackedPaths: enabledPaths,
                primaryTrackedPath: trackedPath
            )
        }

        updateMonitoredPathName()
    }

    /// Accepts current growth by resetting baselines to the current working set sizes.
    /// Optimistic: clears visible growth indicators instantly, then commits to DB.
    func acceptGrowth() async {
        let loading = isLoading
        let autoScanning = isAutoScanning
        let checking = isCheckingGrowth
        let refreshing = isInventoryRefreshInProgress
        guard !loading, !autoScanning, !checking, !refreshing else {
            Logger.inventory.warning("acceptGrowth skipped — busy state: loading=\(loading) autoScanning=\(autoScanning) checking=\(checking) refreshing=\(refreshing)")
            return
        }
        let priorPresentationState = captureGrowthPresentationState()
        isAcceptingGrowth = true
        defer { isAcceptingGrowth = false }

        let enabledPaths = effectiveTrackedPaths(from: SettingsStore.shared.enabledTrackedPaths)
        guard !enabledPaths.isEmpty else { return }

        suppressGrowthIndicators = true
        clearVisibleGrowthIndicators()

        do {
            for trackedPath in enabledPaths {
                try await baselineService.acceptGrowth(for: trackedPath)
            }

            suppressGrowthIndicators = false
            await loadInventoryFromLatestSnapshot(refreshedAt: Date())
            lastAcceptedGrowthAt = Date()
        } catch {
            suppressGrowthIndicators = false
            restoreGrowthPresentationState(priorPresentationState)
            errorMessage = "Couldn't accept growth: \(error.localizedDescription)"
        }
    }

    /// The Refresh button: applies what the watcher reported, then starts a full
    /// scan in the background if the list still needs one.
    func checkGrowth() async {
        guard !isLoading, !isAutoScanning, !isCheckingGrowth else { return }
        isCheckingGrowth = true
        defer { isCheckingGrowth = false }

        // Automatic watcher refreshes are brief, routine maintenance. A manual
        // check should join immediately after one rather than making the enabled
        // refresh button a no-op or visually flicker with every watcher batch.
        while isProcessingRecentChanges {
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
        }

        // Cancel any pending debounced refresh so we can run immediately
        recentChangeTask?.cancel()
        recentChangeTask = nil
        scheduledRecentChangeRefreshAt = nil
        configureFileWatcherIfNeeded()
        await updateMissingFolders()
        let appliedEverything = await performRecentChangeRefresh(includingFolders: true)
        if appliedEverything, missingFolders.isEmpty {
            lastManualRefreshAt = Date()
        }
        startOwedFullScanForUser()
    }

    /// The footer's Retry after failed full scans.
    func retryFullScan() async {
        guard missingFolders.isEmpty, !isReconciling else { return }
        await loadInventory(isAutomatic: true)
    }

    /// Silently reconciles the working set against a fresh full scan.
    /// The inventory remains visible, while the footer reports real scan progress.
    func performSilentReconciliation() async {
        guard Self.enableSilentFullReconciliation else {
            Self.logger.info("Silent full reconciliation disabled")
            return
        }
        guard isPermissionConfirmedForProtectedTraversal else { return }
        guard !isScopeChangeInProgress, !isReconciling, !isLoading, !isAutoScanning, !isInventoryRefreshInProgress else { return }
        isReconciling = true
        defer {
            isReconciling = false
            reconciliationTask = nil
        }

        let enabledPaths = effectiveTrackedPaths(from: SettingsStore.shared.enabledTrackedPaths)
        guard !enabledPaths.isEmpty else { return }

        filesScanned = 0
        isAnalyzingChanges = false
        scanProgress = "Scanning \(enabledPaths[0].displayName)..."
        scanCurrentPath = enabledPaths[0].url.path
        scanCurrentPathDisplay = "."
        prepareAggregateScanProgress(for: enabledPaths)
        scanProgressPercentage = 0.03
        scanEstimatedTotalFiles = 0
        hasReliableScanProgressEstimate = false
        setupProgressStream()
        let progressCallback: (TrackedPath, ScanService.ScanProgress) -> Void = { [weak self] trackedPath, progress in
            self?.progressContinuation?.yield(.progress(trackedPath: trackedPath, progress: progress))
        }
        defer {
            teardownProgressStream()
            scanProgress = ""
            scanCurrentPath = ""
            scanCurrentPathDisplay = ""
            resetAggregateScanProgress()
            scanProgressPercentage = 0.0
            scanEstimatedTotalFiles = 0
            hasReliableScanProgressEstimate = false
            filesScanned = 0
            isAnalyzingChanges = false
        }

        let takenWork = beginFullScan()
        do {
            _ = try await createBaselines(for: enabledPaths, priority: .background, progressCallback: progressCallback)
            endFullScan(takenWork, succeeded: true)
        } catch {
            endFullScan(takenWork, succeeded: false)
            if let scanError = error as? ScanError, case .permissionDenied(let path) = scanError {
                let label = URL(fileURLWithPath: path).lastPathComponent
                runtimeBlockedLocations = [label.isEmpty ? path : label]
                Self.logger.error("Silent reconciliation permission denied at: \(path, privacy: .public)")
            } else {
                Self.logger.error("Silent reconciliation failed: \(error.localizedDescription)")
            }
            return
        }

        guard !Task.isCancelled else {
            presentationStale = true
            return
        }
        scanProgress = "Analyzing inventory..."
        scanCurrentPath = ""
        scanCurrentPathDisplay = ""
        scanProgressPercentage = 1.0
        hasReliableScanProgressEstimate = true
        isAnalyzingChanges = true

        // Silently reload inventory from the new snapshot — no invalidation
        await loadInventoryFromLatestSnapshot(refreshedAt: Date())
    }

    private func startSilentReconciliationIfStale() {
        guard Self.enableSilentFullReconciliation else { return }
        guard isPermissionConfirmedForProtectedTraversal else { return }
        guard !noBaseline else { return }
        guard !isReconciling, !isLoading, !isAutoScanning, !isInventoryRefreshInProgress, !isProcessingRecentChanges else {
            scheduleReconciliationBackstop(minimumDelay: Self.reconciliationBusyRetryDelay)
            return
        }
        guard fullScanWait() == 0 else {
            scheduleReconciliationBackstop()
            return
        }

        guard reconciliationTask == nil else { return }
        reconciliationTask = Task { @MainActor in
            await performSilentReconciliation()
            reconciliationTask = nil
            // Still due means it could not even start: never try again at once.
            scheduleReconciliationBackstop(minimumDelay: fullScanWait() == 0 ? Self.reconciliationBusyRetryDelay : 0)
        }
    }

    /// Owns the periodic full-scan backstop independently from menu appearance.
    private func scheduleReconciliationBackstop(minimumDelay: TimeInterval = 0) {
        reconciliationBackstopTask?.cancel()
        reconciliationBackstopTask = nil

        guard Self.enableSilentFullReconciliation else { return }
        guard isPermissionConfirmedForProtectedTraversal else { return }
        guard !noBaseline else { return }

        let delay = max(minimumDelay, fullScanWait())

        reconciliationBackstopTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            }
            guard !Task.isCancelled, let self else { return }
            // Cleared first: the call below may schedule the next timer.
            self.reconciliationBackstopTask = nil
            self.startSilentReconciliationIfStale()
        }
    }

    private func reconcileDrillDownSelection() {
        guard isDrilledDown else { return }
        guard !isDrillDownTransitionAnimating else { return }

        withAnimationsDisabled {
            guard let currentSelection = selectedInventoryCategory else {
                isDrilledDown = false
                isSubcategoryDrillDown = false
                selectedSubcategory = nil
                return
            }

            if let refreshed = allCategories.first(where: { $0.category == currentSelection.category }) {
                selectedInventoryCategory = refreshed
            } else {
                selectedInventoryCategory = nil
                selectedSubcategory = nil
                isSubcategoryDrillDown = false
                isDrilledDown = false
            }

            if isSubcategoryDrillDown {
                guard let selectedSubcategory else {
                    isSubcategoryDrillDown = false
                    return
                }

                let groups = subcategoryGroupsByCategory[currentSelection.category] ?? []
                if groups.isEmpty, drilldownStore.isBuilding {
                    return
                }

                if let refreshedSubcategory = groups.first(where: { $0.id == selectedSubcategory.id }) {
                    self.selectedSubcategory = refreshedSubcategory
                } else if let refreshedSubcategory = groups.first(where: { $0.displayName == selectedSubcategory.displayName }) {
                    self.selectedSubcategory = refreshedSubcategory
                } else {
                    self.selectedSubcategory = nil
                    isSubcategoryDrillDown = false
                }
            }
        }
    }

    nonisolated static func directFileGroup(for category: GrowthCategory, groups: [SubcategoryGroup]) -> SubcategoryGroup? {
        guard category.supportsSubcategories else {
            return groups.first(where: { $0.subcategory == nil }) ?? groups.first
        }
        return SoloDrill.step(rows: groups.map { _ in .branch }, hasMore: false) == .skip ? groups.first : nil
    }

    nonisolated static func filesBackReturnsToSubcategories(for category: GrowthCategory, groups: [SubcategoryGroup]) -> Bool {
        category.supportsSubcategories && directFileGroup(for: category, groups: groups) == nil
    }

    func openCategory(_ item: CategoryInventoryItem) {
        let fileGroup = Self.directFileGroup(for: item.category, groups: subcategoryGroupsByCategory[item.category] ?? [])
        withAnimationsDisabled {
            selectedInventoryCategory = item
            selectedSubcategory = fileGroup
            isSubcategoryDrillDown = fileGroup != nil
            isDrilledDown = true
        }
        prefetchDrilldownFiles(for: item.category)
    }

    func drillIntoCategory(_ item: CategoryInventoryItem, reveal: @escaping (String) -> Void) {
        guard canStartDrilldownTransition else { return }
        guard drilldownStore.isGroupsPending(for: item.category) else {
            drillIntoLoadedCategory(item, reveal: reveal)
            return
        }
        Task {
            await drilldownStore.loadFiles(for: item.category, trackedPathIds: enabledTrackedPathIDs())
            drillIntoLoadedCategory(item, reveal: reveal)
        }
    }

    private func drillIntoLoadedCategory(_ item: CategoryInventoryItem, reveal: @escaping (String) -> Void) {
        let fileGroup = Self.directFileGroup(for: item.category, groups: subcategoryGroupsByCategory[item.category] ?? [])
        revealSoleFile(of: fileGroup, in: item.category, reveal: reveal) { [weak self] in
            self?.openCategory(item)
        }
    }

    func drillIntoSubcategory(_ group: SubcategoryGroup, reveal: @escaping (String) -> Void) {
        guard canStartDrilldownTransition else { return }
        guard let category = selectedInventoryCategory?.category else { return }
        revealSoleFile(of: group, in: category, reveal: reveal) { [weak self] in
            self?.openSubcategory(group)
        }
    }

    private func revealSoleFile(
        of group: SubcategoryGroup?,
        in category: GrowthCategory,
        reveal: @escaping (String) -> Void,
        orOpen open: @escaping () -> Void
    ) {
        guard let group, group.fileCount == 1 else {
            open()
            return
        }
        Task {
            await drilldownStore.loadFiles(for: category, trackedPathIds: enabledTrackedPathIDs())
            let loaded = drilldownFileGroup(group, in: category)
            let hasMore = CategorySizes.remainingFileCount(loaded) > 0
            if let path = SoloDrill.revealPath(leaves: loaded.topFiles.map(\.path), hasMore: hasMore) {
                reveal(path)
            } else {
                open()
            }
        }
    }

    func soleItemPath(unitRoot: String) async -> String? {
        guard let page = try? await loadPlaceContents(unitRoot: unitRoot) else { return nil }
        return SoloDrill.revealPath(leaves: page.children.map(\.path), hasMore: page.hasMore)
    }

    func openSubcategory(_ group: SubcategoryGroup) {
        guard isDrilledDown, let category = selectedInventoryCategory?.category else { return }
        withAnimationsDisabled {
            selectedSubcategory = group
            isSubcategoryDrillDown = true
        }
        prefetchDrilldownFiles(for: category)
    }

    func closeDrilldownLevel() {
        guard let category = selectedInventoryCategory?.category else { return }
        withAnimationsDisabled {
            let groups = subcategoryGroupsByCategory[category] ?? []
            if isSubcategoryDrillDown, selectedSubcategory != nil, Self.filesBackReturnsToSubcategories(for: category, groups: groups) {
                isSubcategoryDrillDown = false
                selectedSubcategory = nil
            } else {
                isSubcategoryDrillDown = false
                selectedSubcategory = nil
                selectedInventoryCategory = nil
                isDrilledDown = false
            }
        }
    }

    func prefetchDrilldownFiles(for category: GrowthCategory) {
        guard !drilldownStore.isFilesLoaded(for: category),
              !drilldownStore.loadingFileCategories.contains(category) else { return }
        let trackedPathIds = enabledTrackedPathIDs()
        Task { [drilldownStore] in
            await drilldownStore.loadFiles(for: category, trackedPathIds: trackedPathIds)
        }
    }

    func retryDrilldownRead(for category: GrowthCategory?) {
        Task {
            if drilldownStore.groupsReadFailed {
                await reloadDrilldownStore()
            }
            if let category {
                prefetchDrilldownFiles(for: category)
            }
        }
    }

    func drilldownFileGroup(_ group: SubcategoryGroup, in category: GrowthCategory) -> SubcategoryGroup {
        subcategoryGroupsByCategory[category]?.first(where: { $0.id == group.id }) ?? group
    }

    /// The category's groups with their largest files, from the drilldown index.
    func loadSubcategoryBreakdown(for category: GrowthCategory) async -> [SubcategoryGroup] {
        await drilldownStore.loadFiles(for: category, trackedPathIds: enabledTrackedPathIDs())
        return subcategoryGroupsByCategory[category] ?? []
    }

    /// Loads the next page of files for the selected group.
    @discardableResult
    func loadMoreFiles(for group: SubcategoryGroup) async -> SubcategoryGroup? {
        guard let category = selectedInventoryCategory?.category else { return nil }
        guard let updatedGroup = await drilldownStore.loadMoreFiles(
            for: group,
            category: category,
            trackedPathIds: enabledTrackedPathIDs()
        ) else {
            return nil
        }
        guard selectedInventoryCategory?.category == category else { return nil }
        if selectedSubcategory?.id == updatedGroup.id {
            selectedSubcategory = updatedGroup
        }
        return updatedGroup
    }

    /// The biggest direct children of a place (a unit root), from the place index.
    func loadPlaceContents(unitRoot: String, offset: Int = 0) async throws -> PlaceContentsPage {
        try await drilldownStore.placeContents(
            unitRoot: unitRoot,
            trackedPathIds: enabledTrackedPathIDs(),
            offset: offset
        )
    }

    /// What each child of a place changed in a row's span, with its size now.
    func loadPlaceChanges(unitRoot: String, span: PlaceChangeSpan) async throws -> PlaceChanges {
        try await drilldownStore.placeChanges(
            unitRoot: unitRoot,
            trackedPathIds: enabledTrackedPathIDs(),
            span: span
        )
    }

    private func enabledTrackedPathIDs() -> [UUID] {
        effectiveTrackedPaths(from: SettingsStore.shared.enabledTrackedPaths).map(\.id)
    }

    /// Re-reads the drilldown groups (and loaded files) after an inventory
    /// load, then maps the drilldown selection onto the fresh groups.
    func reloadDrilldownStore() async {
        await drilldownStore.reload(trackedPathIds: enabledTrackedPathIDs())
        reconcileDrillDownSelection()
    }

    /// Builds the drilldown index of paths upgraded from an older database,
    /// off the main actor, then shows it.
    func rebuildDrilldownIndexIfNeeded() {
        isDrilldownIndexRebuildRunning = true
        Task { [weak self] in
            defer { self?.isDrilldownIndexRebuildRunning = false }
            let result = await Task.detached(priority: .utility) { () -> Result<[String], Error> in
                do {
                    return .success(try await DatabaseManager.shared.rebuildDrilldownIndexIfNeeded())
                } catch {
                    return .failure(error)
                }
            }.value
            switch result {
            case .success(let rebuilt):
                guard !rebuilt.isEmpty else { return }
                await self?.reloadDrilldownStore()
            case .failure(let error):
                Self.logger.error("Drilldown index rebuild failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// After watcher deltas, refills groups whose stored top files got
    /// shorter. Batches join a waiting pass, so steady writing cannot postpone it.
    private func scheduleDrilldownRefill() {
        guard drilldownRefillTask == nil else { return }
        drilldownRefillTask = Task { [weak self] in
            try? await Task.sleep(for: Self.drilldownRefillInterval)
            guard let self else { return }
            self.drilldownRefillTask = nil
            let trackedPathIds = self.enabledTrackedPathIDs()
            let refilled = await Task.detached(priority: .utility) { () -> Int in
                var refilled = 0
                for trackedPathId in trackedPathIds {
                    refilled += (try? await DatabaseManager.shared.refillShortTopGroups(trackedPathId: trackedPathId)) ?? 0
                }
                return refilled
            }.value
            guard refilled > 0 else { return }
            await self.reloadDrilldownStore()
        }
    }

    private func directoryExistsOffMain(_ url: URL) async -> Bool {
        let standardizedURL = url.standardizedFileURL
        return await Task.detached(priority: .utility) {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: standardizedURL.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }.value
    }

    /// Takes the initial snapshot for enabled paths
    func takeInitialSnapshot() async {
        let enabledPaths = effectiveTrackedPaths(from: SettingsStore.shared.enabledTrackedPaths)

        // If no paths are enabled, try to enable the default path
        var pathsToTry = enabledPaths
        if pathsToTry.isEmpty {
            if let defaultPath = SettingsStore.shared.allTrackedPaths.first(where: { $0.isDefault }) {
                if await directoryExistsOffMain(defaultPath.url) {
                    SettingsStore.shared.setPathEnabled(defaultPath, enabled: true)
                    pathsToTry = effectiveTrackedPaths(from: SettingsStore.shared.enabledTrackedPaths)
                } else {
                    errorMessage = "Default path not found. Please configure a valid path in Settings."
                    return
                }
            }
        }

        guard let trackedPath = pathsToTry.first else {
            errorMessage = "No valid paths configured. Please add a path in Settings."
            return
        }

        isLoading = true
        errorMessage = nil
        filesScanned = 0
        isAnalyzingChanges = false
        scanProgress = "Taking initial snapshot for \(trackedPath.displayName)..."
        scanCurrentPathDisplay = "."
        // Reset progress percentage at scan start (ISS-033)
        scanProgressPercentage = 0.0
        scanEstimatedTotalFiles = 0
        hasReliableScanProgressEstimate = false

        do {
            await armFileWatcherBeforeFullScanIfNeeded(for: pathsToTry)
            _ = try await createBaselines(for: pathsToTry) { _, _ in }
            noBaseline = false
            scanProgress = ""
            scanCurrentPath = ""
            scanCurrentPathDisplay = ""

            // Refresh storage space after baseline creation (ISS-042)
            updateFreeSpace()

        } catch {
            if let scanError = error as? ScanError, case .cancelled = scanError {
                scanProgress = "Cancelled"
                scanCurrentPath = ""
                scanCurrentPathDisplay = ""
            } else {
                errorMessage = error.localizedDescription
            }
        }

        isLoading = false
        scanProgress = ""
        scanCurrentPath = ""
        scanCurrentPathDisplay = ""
        scanProgressPercentage = 0.0
        scanEstimatedTotalFiles = 0
        hasReliableScanProgressEstimate = false
    }

    /// Auto-initializes the app on first launch (zero-friction onboarding)
    /// Silently takes an initial snapshot if none exist
    func autoInitializeIfNeeded() async {
        // Check if we already have snapshots
        let hasSnapshots = await baselineService.hasBaseline()

        if hasSnapshots {
            noBaseline = false
            if lastFullScanCompletedAt == nil {
                await checkBaseline()
            }
            return
        }

        // Enable default path if needed
        let enabledPaths = effectiveTrackedPaths(from: SettingsStore.shared.enabledTrackedPaths)
        if enabledPaths.isEmpty {
            if let defaultPath = SettingsStore.shared.allTrackedPaths.first(where: { $0.isDefault }) {
                if await directoryExistsOffMain(defaultPath.url) {
                    SettingsStore.shared.setPathEnabled(defaultPath, enabled: true)
                }
            }
        }

        let pathsToScan = effectiveTrackedPaths(from: SettingsStore.shared.enabledTrackedPaths)
        guard let _ = primaryTrackedPath(from: pathsToScan) else {
            return
        }

        // Take snapshot silently in background (isAutoScanning = true to avoid blocking UI)
        isAutoScanning = true

        do {
            await armFileWatcherBeforeFullScanIfNeeded(for: pathsToScan)
            _ = try await createBaselines(for: pathsToScan) { _, _ in }
            noBaseline = false
        } catch {
            // Silent failure - auto-init is optional
        }

        isAutoScanning = false
    }

    /// Stops the current scan
    func stopScan() async {
        // A running reconciliation clears its own state once it has wound down.
        reconciliationTask?.cancel()
        await ScanService.shared.cancelScan()
        scanProgress = "Stopping..."

        // Clear scan start time to skip minimum display delay
        scanStartTime = nil
    }

    /// Checks if baseline exists without triggering a scan.
    /// Lightweight: only checks for snapshot existence, does not load full inventory.
    func checkBaseline() async {
        await checkBaseline(trackedPathsOverride: SettingsStore.shared.enabledTrackedPaths)
    }

    func checkBaseline(trackedPathsOverride: [TrackedPath]) async {
        let trackedPaths = effectiveTrackedPaths(from: trackedPathsOverride)
        guard !trackedPaths.isEmpty else {
            noBaseline = true
            lastAutomaticScanAt = nil
            updateMonitoredPathName()
            return
        }

        lastAutomaticScanAt = nil
        var hasAnySnapshot = false
        for trackedPath in trackedPaths {
            if let snapshots = try? await DatabaseManager.shared
                .fetchRecentSnapshots(trackedPathId: trackedPath.id, limit: 1),
               let snapshot = snapshots.first {
                hasAnySnapshot = true
                if lastAutomaticScanAt == nil || snapshot.createdAt > lastAutomaticScanAt! {
                    lastAutomaticScanAt = snapshot.createdAt
                }
            }
        }
        noBaseline = !hasAnySnapshot
        if hasAnySnapshot, lastFullScanCompletedAt == nil {
            lastFullScanCompletedAt = lastAutomaticScanAt
        }
        updateMonitoredPathName()
        configureFileWatcherIfNeeded()
    }

    func setDatabaseOpening(_ opening: Bool) {
        isDatabaseOpening = opening
        updateMenuBarActivityEffect()
    }

    func configureMonitoringOnLaunch() async {
        let trackedPaths = effectiveTrackedPaths(from: SettingsStore.shared.enabledTrackedPaths)
        let scanRoots = trackedPaths.map(\.url.standardizedFileURL)
        let accessReport = await PermissionsService.shared.evaluateScanScopeAccessAsync(scanRootURLs: scanRoots)
        isPermissionConfirmedForProtectedTraversal = accessReport.isGranted
        await checkBaseline(trackedPathsOverride: trackedPaths)
        await updateMissingFolders()
        oweFullScanAfterWatchGap()
        rebuildDrilldownIndexIfNeeded()
        scheduleReconciliationBackstop()
    }

    /// Loads just category totals from the pre-computed workingSetCategoryTotal table.
    /// No growth stories, no trends — just sizes. Near-instant.
    func loadQuickInventory() async -> Bool {
        let enabledPaths = effectiveTrackedPaths(from: SettingsStore.shared.enabledTrackedPaths)
        guard !enabledPaths.isEmpty else { return false }

        var itemsByCategory: [GrowthCategory: Int64] = [:]
        for trackedPath in enabledPaths {
            guard let totals = try? await DatabaseManager.shared
                .fetchWorkingSetCategoryTotals(for: trackedPath.id) else { continue }
            for item in totals {
                itemsByCategory[item.category, default: 0] += item.currentSizeBytes
            }
        }
        guard !itemsByCategory.isEmpty else { return false }

        let items = itemsByCategory.map {
            CategoryInventoryItem(category: $0.key, currentSizeBytes: $0.value,
                                  recentGrowthStory: nil)
        }.sorted(by: Self.inventorySortsBefore)

        applyQuickInventory(items)
        noBaseline = false
        await reloadDrilldownStore()
        return true
    }

    private func applyQuickInventory(_ items: [CategoryInventoryItem]) {
        let quickTotalsByCategory = Dictionary(uniqueKeysWithValues: items.map { ($0.category, $0.currentSizeBytes) })
        let currentTotalsByCategory = Dictionary(uniqueKeysWithValues: allCategories.map { ($0.category, $0.currentSizeBytes) })

        guard quickTotalsByCategory != currentTotalsByCategory else {
            return
        }

        let existingItemsByCategory = Dictionary(uniqueKeysWithValues: allCategories.map { ($0.category, $0) })
        let mergedItems = items.map { item in
            guard var existing = existingItemsByCategory[item.category] else {
                return item
            }
            existing.currentSizeBytes = item.currentSizeBytes
            return existing
        }.sorted(by: Self.inventorySortsBefore)

        withAnimationsDisabled {
            allCategories = mergedItems
        }
    }

    private func applyInventory(
        _ inventory: [CategoryInventoryItem],
        snapshotIDsByPath: [UUID: Int64],
        baselineDate: Date?
    ) {
        let visibleInventory = inventory.map {
            suppressGrowthIndicators ? suppressedGrowthItem(from: $0) : $0
        }.sorted(by: Self.inventorySortsBefore)

        if allCategories != visibleInventory { allCategories = visibleInventory }
        currentInventorySnapshotIDsByPath = snapshotIDsByPath
        if growthBaselineDate != baselineDate { growthBaselineDate = baselineDate }

        reconcileDrillDownSelection()
        // Every journal write (watcher refresh, full scan, accept) ends in an
        // inventory reload, so this is where the change list follows it.
        scheduleChangeFeedRefresh()
    }

    /// Recomputes the change list after journal writes, at most once per
    /// interval. Writes join a waiting read, so steady writing cannot postpone it;
    /// a write during the read schedules the next one.
    func scheduleChangeFeedRefresh() {
        guard changeFeedRefreshTask == nil else { return }
        changeFeedRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: Self.changeFeedInterval)
            guard let self else { return }
            self.changeFeedRefreshTask = nil
            await self.refreshChangeFeed()
        }
    }

    /// Reads the change list now. The value is replaced only when it differs,
    /// so an unchanged journal does not redraw the list.
    func refreshChangeFeed() async {
        changeFeedRefreshCount += 1
        let trackedPaths = effectiveTrackedPaths(from: SettingsStore.shared.enabledTrackedPaths)
        let result: ChangeFeedResult
        do {
            let oldestSnapshot = try await growthJournalService.oldestCompleteSnapshotDate(trackedPaths: trackedPaths)
            let watchingSince = HistoryStart.remember(oldestSnapshot: oldestSnapshot)
            let feed = try await growthJournalService.changeFeed(
                trackedPaths: trackedPaths,
                watchingSince: watchingSince
            )
            let catalog = await AppCatalogProvider.shared.catalog(resolving: feed.ownerAppIdentifiers)
            result = .loaded(feed.resolvingOwners(with: catalog))
        } catch {
            Self.logger.error("Failed to read change feed: \(error.localizedDescription, privacy: .public)")
            result = .failed
        }
        if result != changeFeed {
            changeFeed = result
        }
        await refreshStorageHistory()
    }

    private func refreshStorageHistory() async {
        let history: StorageHistory?
        if let trackedPath = primaryTrackedPath() {
            do {
                history = try await growthJournalService.storageHistory(trackedPath: trackedPath)
            } catch {
                Self.logger.error("Failed to read storage history: \(error.localizedDescription, privacy: .public)")
                history = nil
            }
        } else {
            history = .empty
        }
        if history != storageHistory {
            storageHistory = history
        }
    }

    private func clearInventoryState() {
        withAnimationsDisabled {
            allCategories = []
            drilldownStore.clear()
            selectedInventoryCategory = nil
            selectedSubcategory = nil
            isDrilledDown = false
            isSubcategoryDrillDown = false
            reconciliationResult = nil
            currentInventorySnapshotIDsByPath = [:]
            growthBaselineDate = nil
        }
        scheduleChangeFeedRefresh()
    }

    private func suppressedGrowthItem(from item: CategoryInventoryItem) -> CategoryInventoryItem {
        var updated = item
        updated.recentGrowthStory = nil
        return updated
    }

    private func captureGrowthPresentationState() -> GrowthPresentationState {
        GrowthPresentationState(allCategories: allCategories)
    }

    private func clearVisibleGrowthIndicators() {
        withAnimationsDisabled {
            allCategories = allCategories
                .map(suppressedGrowthItem(from:))
                .sorted(by: Self.inventorySortsBefore)
            reconcileDrillDownSelection()
        }
    }

    private func restoreGrowthPresentationState(_ state: GrowthPresentationState) {
        withAnimationsDisabled {
            allCategories = state.allCategories
            reconcileDrillDownSelection()
        }
    }

    private func withAnimationsDisabled(_ updates: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, updates)
    }

    private func updateMonitoredPathName() {
        if let path = primaryTrackedPath() {
            monitoredPathName = path.displayName
        } else {
            monitoredPathName = "None"
        }
    }

    static let finderBundleIdentifier = "com.apple.finder"

    func revealInFinder(path: String) {
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        NSApp.yieldActivation(toApplicationWithBundleIdentifier: Self.finderBundleIdentifier)
        switch FinderReveal.target(forPath: path, isDirectory: isDirectory.boolValue) {
        case .select(let url):
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .open(let folder):
            Self.logger.info("Opening hidden iCloud container folder instead of selecting: \(folder.path, privacy: .private)")
            if !NSWorkspace.shared.open(folder) {
                Self.logger.error("Finder could not open \(folder.path, privacy: .private)")
            }
        }
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.finderBundleIdentifier).first?.activate()
    }

    /// Shows a folder picker dialog for onboarding
    /// - Parameter completion: Called with the selected folder URL, or nil if cancelled
    func showOnboardingFolderPicker(completion: @escaping (URL?) -> Void) {
        suspendPanelAutoClose()

        // Store original level and hide the dropdown panel
        let originalLevel = panel?.level
        let wasVisible = panel?.isVisible ?? false

        // Order out the panel so file picker can take focus
        panel?.orderOut(nil)

        // Create and configure the open panel
        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = false
        openPanel.canChooseDirectories = true
        openPanel.allowsMultipleSelection = false
        openPanel.message = "Choose a folder to track disk usage"
        openPanel.level = .floating  // Ensure it's above other windows

        // Show the panel
        openPanel.begin { [weak self] response in
            DispatchQueue.main.async {
                self?.resumePanelAutoClose()

                // Restore dropdown panel if it was visible
                if let dropdownPanel = self?.panel, wasVisible {
                    dropdownPanel.level = originalLevel ?? .statusBar
                    NSApp.activate()
                    dropdownPanel.makeKeyAndOrderFront(nil)
                    self?.isPopoverShown = true
                }

                if response == .OK, let url = openPanel.url {
                    completion(url)
                } else {
                    completion(nil)
                }
            }
        }

        // Activate the app and bring file picker to front after a brief delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            NSApp.activate()
            openPanel.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    /// Opens the menu bar panel if it isn't already visible
    func showPopover() {
        if let panel = panel, panel.isVisible { return }
        togglePopover()
    }

    /// Tracks whether the panel's SwiftUI hosting view has been installed.
    private var panelHostingViewInstalled = false

    // The hosting view remains installed across ordinary hide/show cycles so
    // SwiftUI @State and in-memory drilldown caches survive reopen.

    @objc private func togglePopover() {
        guard !isDatabaseOpening else { return }
        guard let button = statusItem?.button else {
            return
        }

        if let panel = panel, panel.isVisible {
            panel.orderOut(nil)
            isPopoverShown = false
            panelAutoCloseSuspensionCount = 0
            panel.closesOnResignKey = true
        } else {
            guard let buttonWindow = button.window,
                  buttonWindow.screen != nil else {
                return
            }

            // Lazily install the SwiftUI hosting view on first show and keep it
            // across hide/show so @State and in-memory drilldown survive reopen.
            if !panelHostingViewInstalled {
                panelHostingViewInstalled = true
                let panelContent = NSHostingView(rootView: MenuBarView(manager: self))
                panelContent.frame = NSRect(x: 0, y: 0, width: 320, height: 480)
                // Keep the hosting view transparent so the glass shows through;
                // otherwise the SwiftUI backing flattens the blur/refraction.
                panelContent.wantsLayer = true
                panelContent.layer?.backgroundColor = .clear
                panelContent.layer?.isOpaque = false
                panel?.setContent(panelContent)
            }

            panelAutoCloseSuspensionCount = 0
            panel?.closesOnResignKey = true

            NSApp.activate()

            let buttonFrameInWindow = button.convert(button.bounds, to: nil)
            let buttonFrameInScreen = buttonWindow.convertToScreen(buttonFrameInWindow)

            let panelWidth: CGFloat = 320
            let panelHeight: CGFloat = 480

            let panelX = buttonFrameInScreen.origin.x + buttonFrameInScreen.size.width - panelWidth
            let panelY = buttonFrameInScreen.origin.y - panelHeight - 5

            let panelFrame = NSRect(x: panelX, y: panelY, width: panelWidth, height: panelHeight)

            panel?.setFrame(panelFrame, display: true)
            panel?.makeKeyAndOrderFront(nil)
            isPopoverShown = true
            maybeCheckForUpdatesInBackgroundWhenOpeningPanel()
        }
    }

    private func maybeCheckForUpdatesInBackgroundWhenOpeningPanel() {
        guard isUpdaterAvailable, !isUpdateAvailable,
              let checkForUpdatesInBackgroundHandler else {
            return
        }

        let lastCheck = lastUpdateCheckDate
        if let lastCheck,
           Date().timeIntervalSince(lastCheck) < Self.panelOpenUpdateCheckCooldown {
            return
        }

        checkForUpdatesInBackgroundHandler()
    }

    /// Updates free space only if it's been more than 2 seconds since the last update
    /// This prevents excessive disk checks while keeping data reasonably fresh (ISS-032)
    /// Reduced from 5s to 2s for better real-time feedback in menu bar
    func updateFreeSpaceIfNeeded() {
        let cacheInterval: TimeInterval = 2.0 // 2 seconds (reduced for ISS-032)

        if let lastUpdate = lastFreeSpaceUpdate,
           Date().timeIntervalSince(lastUpdate) < cacheInterval {
            // Cache hit - skip disk check
            return
        }

        updateFreeSpace()
        lastFreeSpaceUpdate = Date()
    }

    func updateFreeSpace() {
        let targetURL = primaryTrackedPath()?.url ?? FileManager.default.homeDirectoryForCurrentUser
        guard let space = DiskSpaceService.shared.getSpace(for: targetURL) else {
            updateFreeSpaceDisplay("Prunr")
            lastFreeSpaceUpdate = Date()
            if let result = reconciliationResult {
                reconciliationResult = result.withUpdatedFreeSpace(nil)
            }
            return
        }
        let free = space.freeBytes
        let total = space.totalBytes

        self.freeBytes = free
        self.totalBytes = total
        self.usedBytes = total - free

        if free > 0 {
            let gb = Double(free) / 1_000_000_000
            if gb >= 1000 {
                let tb = gb / 1000
                updateFreeSpaceDisplay("\(String(format: "%.1f", tb)) TB")
            } else {
                updateFreeSpaceDisplay("\(String(format: "%.1f", gb)) GB")
            }
        } else {
            updateFreeSpaceDisplay("Prunr")
        }

        lastFreeSpaceUpdate = Date()

        if total > 0 {
            let freeRatio = Double(free) / Double(total)
            isUnderDiskPressure = freeRatio < 0.15 || free < 40_000_000_000
        } else {
            isUnderDiskPressure = false
        }

        if let result = reconciliationResult {
            reconciliationResult = result.withUpdatedFreeSpace(free)
        }
    }

    func updateFreeSpaceDisplay(_ freeSpace: String) {
        statusItem?.button?.title = freeSpace
    }

    private var shouldPulseActivity: Bool {
        isDatabaseOpening || isLoading || isAutoScanning
    }

    var isActivityPulseActive: Bool {
        activityPulseTimer != nil
    }

    private func updateMenuBarActivityEffect() {
        if shouldPulseActivity {
            startActivityPulseIfNeeded()
        } else {
            stopActivityPulse()
        }
    }

    private func startActivityPulseIfNeeded() {
        guard activityPulseTimer == nil else { return }

        applyStatusItemAlpha(0.94, animated: true)
        pulseAtLowAlpha = true

        activityPulseTimer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard self.shouldPulseActivity else {
                    self.stopActivityPulse()
                    return
                }

                self.pulseAtLowAlpha.toggle()
                let targetAlpha: CGFloat = self.pulseAtLowAlpha ? 0.86 : 0.98
                self.applyStatusItemAlpha(targetAlpha, animated: true)
            }
        }
    }

    private func stopActivityPulse() {
        activityPulseTimer?.invalidate()
        activityPulseTimer = nil
        pulseAtLowAlpha = false
        applyStatusItemAlpha(1.0, animated: true)
    }

    private func applyStatusItemAlpha(_ alpha: CGFloat, animated: Bool) {
        guard let button = statusItem?.button else { return }

        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.45
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                button.animator().alphaValue = alpha
            }
        } else {
            button.alphaValue = alpha
        }
    }

    /// Starts continuous updates to keep menu bar in sync (ISS-042)
    private func startRealtimeUpdates() {
        updateTimer?.invalidate()

        updateTimer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateFreeSpace()
                self?.configureFileWatcherIfNeeded()
                self?.rememberListCompleteThrough()
                await self?.updateMissingFolders()
            }
        }
    }

    func closePopover() {
        if isPopoverShown {
            // Close panel if using panel mode (keep hosting view installed)
            if let panel = panel, panel.isVisible {
                panel.orderOut(nil)
            }
            isPopoverShown = false

            // Reset auto-close suspension state when manually closing
            panelAutoCloseSuspensionCount = 0
            panel?.closesOnResignKey = true
        }
    }

    private func suspendPanelAutoClose() {
        panelAutoCloseSuspensionCount += 1
        panel?.closesOnResignKey = false
    }

    private func resumePanelAutoClose() {
        panelAutoCloseSuspensionCount = max(0, panelAutoCloseSuspensionCount - 1)
        panel?.closesOnResignKey = panelAutoCloseSuspensionCount == 0
    }

    // MARK: - Actions

    #if DEBUG
    @objc private func createTestDataAction() {
        // Run in background with low priority to avoid blocking UI
        Task.detached(priority: .utility) {
            await self.generateTestData()
        }
    }

    /// Generates test data at the default test path
    /// Creates files in paths that match category patterns for testing
    /// Includes comprehensive boundary folders for testing boundary detection
    func generateTestData() async {
        let testDataPath = NSTemporaryDirectory() + "prunr_test_data"
        let fm = FileManager.default
        let baseURL = URL(fileURLWithPath: testDataPath)

        do {
            // Create base directory
            try fm.createDirectory(at: baseURL, withIntermediateDirectories: true)

            let timestamp = Int(Date().timeIntervalSince1970)

            // MARK: - Category-specific test data (existing)

            let categoryPaths: [(path: String, sizeKB: Int, fileCount: Int)] = [
                // Library/Caches (matches libraryCaches)
                ("Library/Caches", 200, 3),           // 0.6 MB
                // Downloads (matches downloads)
                ("Downloads", 500, 2),                // 1 MB
                // node_modules (matches nodeModules)
                ("node_modules", 300, 2),             // 0.6 MB
                // .Trash (matches trash)
                (".Trash", 100, 2),                  // 0.2 MB
                // Documents (won't match, goes to other)
                ("Documents", 400, 2),                // 0.8 MB
                // Logs (won't match, goes to other)
                ("logs", 100, 2),                     // 0.2 MB
            ]

            var totalCreated = 0
            for folder in categoryPaths {
                let folderURL = baseURL.appendingPathComponent(folder.path)
                try fm.createDirectory(at: folderURL, withIntermediateDirectories: true)

                let sizeBytes = folder.sizeKB * 1024

                for i in 1...folder.fileCount {
                    let fileName = "file_\(timestamp)_\(i)_\(arc4random() % 10000).dat"
                    let fileURL = folderURL.appendingPathComponent(fileName)

                    var bytes = [UInt8](repeating: 0, count: sizeBytes)
                    for j in 0..<sizeBytes {
                        bytes[j] = UInt8.random(in: 0...255)
                    }
                    try Data(bytes).write(to: fileURL)
                    totalCreated += sizeBytes
                }
            }

            // MARK: - Big file for testing big file display

            // Create one "big file" (105MB) in Downloads to test big file display
            let downloadsURL = baseURL.appendingPathComponent("Downloads")
            let bigFileSizeBytes = 105 * 1024 * 1024 // 105 MB
            let bigFileName = "big_test_file_\(timestamp).dat"
            let bigFileURL = downloadsURL.appendingPathComponent(bigFileName)

            // Create big file in chunks to avoid memory issues
            let chunkSize = 1024 * 1024 // 1 MB chunks
            var bigFileData = Data()
            for _ in 0..<(bigFileSizeBytes / chunkSize) {
                let chunk = [UInt8](repeating: UInt8.random(in: 0...255), count: chunkSize)
                bigFileData.append(contentsOf: chunk)
            }
            try bigFileData.write(to: bigFileURL)
            totalCreated += bigFileSizeBytes

            // MARK: - Boundary-specific test data for comprehensive testing

            // Test project structure with various boundary folders
            let testProjects = [
                // JavaScript project
                ("project_js", [
                    ".git": (50, 5),           // 50MB in boundary
                    "node_modules": (60, 3),   // 60MB in boundary
                    "src": (5, 2),             // 5MB in regular folder
                ]),
                // Python project
                ("project_py", [
                    ".git": (55, 5),           // 55MB in boundary
                    ".venv": (60, 3),          // 60MB in boundary
                    "venv": (60, 3),           // 60MB in boundary (alt)
                    "src": (5, 2),             // 5MB in regular folder
                ]),
                // Rust project
                ("project_rust", [
                    ".git": (50, 5),           // 50MB in boundary
                    "target": (70, 4),         // 70MB in boundary
                    "src": (5, 2),             // 5MB in regular folder
                ]),
                // Xcode project
                ("project_ios", [
                    ".git": (50, 5),           // 50MB in boundary
                    "DerivedData": (80, 3),    // 80MB in boundary
                    ".swiftpm": (60, 2),       // 60MB in boundary
                    "Pods": (60, 3),           // 60MB in boundary
                    "src": (5, 2),             // 5MB in regular folder
                ]),
                // Build-heavy project
                ("project_build", [
                    ".git": (50, 5),           // 50MB in boundary
                    "build": (70, 4),          // 70MB in boundary
                    ".build": (70, 4),         // 70MB in boundary (alt)
                    "src": (5, 2),             // 5MB in regular folder
                ]),
                // Dependency-heavy project
                ("project_deps", [
                    ".git": (50, 5),           // 50MB in boundary
                    "vendor": (65, 3),         // 65MB in boundary
                    "third_party": (65, 3),    // 65MB in boundary
                    "src": (5, 2),             // 5MB in regular folder
                ]),
                // Cache-heavy project
                ("project_cache", [
                    ".git": (50, 5),           // 50MB in boundary
                    ".cache": (60, 3),         // 60MB in boundary
                    "Cache": (60, 3),          // 60MB in boundary (alt)
                    "src": (5, 2),             // 5MB in regular folder
                ]),
            ]

            // Create boundary test projects
            for (projectName, folders) in testProjects {
                let projectURL = baseURL.appendingPathComponent(projectName)
                try fm.createDirectory(at: projectURL, withIntermediateDirectories: true)

                for (folderName, (sizeMB, fileCount)) in folders {
                    let folderURL = projectURL.appendingPathComponent(folderName)
                    try fm.createDirectory(at: folderURL, withIntermediateDirectories: true)

                    let sizeBytes = sizeMB * 1024 * 1024 // Convert MB to bytes

                    for i in 1...fileCount {
                        let fileName = "\(folderName)_\(timestamp)_\(i)_\(arc4random() % 10000).dat"
                        let fileURL = folderURL.appendingPathComponent(fileName)

                        // For large files, create in chunks to avoid memory issues
                        if sizeBytes > 10 * 1024 * 1024 { // > 10MB
                            var fileData = Data()
                            let chunkSize = 1024 * 1024 // 1 MB chunks
                            for _ in 0..<(sizeBytes / chunkSize) {
                                let chunk = [UInt8](repeating: UInt8.random(in: 0...255), count: chunkSize)
                                fileData.append(contentsOf: chunk)
                            }
                            try fileData.write(to: fileURL)
                        } else {
                            var bytes = [UInt8](repeating: 0, count: sizeBytes)
                            for j in 0..<sizeBytes {
                                bytes[j] = UInt8.random(in: 0...255)
                            }
                            try Data(bytes).write(to: fileURL)
                        }
                        totalCreated += sizeBytes
                    }
                }

                // Create a small config file in each project
                let configFile = projectURL.appendingPathComponent("config.txt")
                try "Test config file".data(using: .utf8)?.write(to: configFile)
            }

            Self.logger.info("Created \(Double(totalCreated) / 1024.0 / 1024.0) MB of test data")
            Self.logger.info("Categories: Library/Caches, Downloads, node_modules, .Trash, other")
            Self.logger.info("Big file: 105 MB file in Downloads (tests >= 100MB threshold)")
            Self.logger.info("Boundary test projects: 7 projects with comprehensive boundary folders")
            Self.logger.info("  - project_js: .git, node_modules, src")
            Self.logger.info("  - project_py: .git, .venv, venv, src")
            Self.logger.info("  - project_rust: .git, target, src")
            Self.logger.info("  - project_ios: .git, DerivedData, .swiftpm, Pods, src")
            Self.logger.info("  - project_build: .git, build, .build, src")
            Self.logger.info("  - project_deps: .git, vendor, third_party, src")
            Self.logger.info("  - project_cache: .git, .cache, Cache, src")

        } catch {
            Self.logger.error("Failed to create test data: \(error.localizedDescription, privacy: .public)")
        }
    }
    #endif

    private func configureFileWatcherIfNeeded() {
        guard !isDatabaseOpening else { return }
        guard Self.enableAutomaticFileWatcher else {
            watchedPaths = []
            Task { @MainActor in
                if let watcher = fileEventsWatcher {
                    watcher.stop()
                }
                fileEventsWatcher = nil
            }
            return
        }
        guard !noBaseline else {
            watchedPaths = []
            Task { @MainActor in
                if let watcher = fileEventsWatcher {
                    watcher.stop()
                }
                fileEventsWatcher = nil
            }
            return
        }

        let enabledPaths = effectiveTrackedPaths(from: SettingsStore.shared.enabledTrackedPaths)
        let urls = watcherURLs(for: enabledPaths)
        let watchedSignature = urls.map(\.path)

        if watchedSignature == watchedPaths {
            Task { @MainActor in
                if let watcher = fileEventsWatcher, watcher.isRunning {
                    return
                }
                await configureFileWatcher(with: urls)
            }
            return
        }

        watchedPaths = watchedSignature
        Task { @MainActor in
            await configureFileWatcher(with: urls)
        }
    }

    @MainActor
    private func configureFileWatcher(with urls: [URL]) async {
        if let watcher = fileEventsWatcher {
            watcher.stop()
        }
        fileEventsWatcher = nil

        guard !urls.isEmpty else {
            return
        }

        // Refresh custom ignores cache before starting watcher
        FSEventsNoiseFilter.refreshCustomIgnoresCache()

        let watcher = FSEventsWatcher(pathsToWatch: urls, coalescingInterval: 1.0)
        watcher.setOnChange { [weak self] changeBatch in
            self?.recordFileWatcherChangeBatch(changeBatch)
        }
        fileEventsWatcher = watcher
        // The unit-test host must not run a live FSEvents stream: its dropped-stream
        // events trigger stray automatic full scans that empty other tests' fixtures.
        if !TestHost.isActive {
            watcher.start()
        }
    }

    @MainActor
    func recordFileWatcherChangeBatch(_ changeBatch: FSEventsWatcher.ChangeBatch) {
        let fullScanIsRunning = isLoading || isAutoScanning || isReconciling
        let isDirty = changeBatch.requiresFullRescan || changeBatch.dirtyReason != nil
        if isDirty {
            let reason = changeBatch.dirtyReason ?? "stream-rescan-required"
            Logger.fsEvents.notice(
                "Burst: reason=\(reason, privacy: .public) folders=\(changeBatch.changedFolders.count) raw=\(changeBatch.rawEventCount) scanRunning=\(fullScanIsRunning)"
            )
            lastBurstAt = Date()
            if changeBatch.changedFolders.isEmpty {
                oweFullScan(FullScanDebt(reason: reason, since: Date()))
            } else {
                enqueueChangedFolders(changeBatch.changedFolders)
            }
        }

        let filteredPaths = filteredRecentChangePaths(from: changeBatch.changedPaths)
        if !filteredPaths.isEmpty {
            lastFileEventAt = Date()
            enqueuePendingRecentChangePaths(filteredPaths, source: "watcher")
        }

        perfMeter.recordBatch(
            rawEvents: changeBatch.rawEventCount,
            filteredPaths: filteredPaths.count,
            dirty: isDirty
        )

        guard hasPendingRecentChanges, !fullScanIsRunning else { return }
        schedulePendingRecentChangeRefresh()
    }

    // MARK: - Owed Full Scan

    /// Initial delay before an owed full scan, so a burst can settle.
    private static let dirtyRootInitialDelay: TimeInterval = 15
    /// Upper bound for the delay that doubles while scans keep leaving a debt.
    private static let dirtyRootMaxDelay: TimeInterval = 30 * 60
    /// Reading in the middle of an install would miss its end, so a full scan or
    /// a folder read waits until the bursts pause, but not longer than this.
    private static let burstQuietTime: TimeInterval = 10
    private static let maxBurstWaitForScan: TimeInterval = 10 * 60
    private static let maxBurstWaitForFolders: TimeInterval = 60

    private func oweFullScan(_ debt: FullScanDebt) {
        fullScanDebt = fullScanDebt?.merged(with: debt) ?? debt
        updateHasPendingRecentChanges()
    }

    private func updateHasPendingRecentChanges() {
        let pending = fullScanDebt != nil || !pendingRecentChangePaths.isEmpty || !changedFolders.isEmpty
        if hasPendingRecentChanges != pending { hasPendingRecentChanges = pending }
    }

    private struct OwedWork {
        let debt: FullScanDebt?
        let paths: Set<URL>
        let folders: [String: Date]
    }

    private func dropOwedWork() {
        fullScanDebt = nil
        pendingRecentChangePaths.removeAll()
        changedFolders.removeAll()
        updateHasPendingRecentChanges()
    }

    /// A full scan reads everything from disk, so it takes over what is owed and queued.
    private func beginFullScan() -> OwedWork {
        cancelScheduledRefreshes()
        let taken = OwedWork(debt: fullScanDebt, paths: pendingRecentChangePaths, folders: changedFolders)
        dropOwedWork()
        return taken
    }

    private func endFullScan(_ taken: OwedWork, succeeded: Bool) {
        if !succeeded {
            pendingRecentChangePaths.formUnion(taken.paths)
            changedFolders.merge(taken.folders, uniquingKeysWith: min)
            if let debt = taken.debt { oweFullScan(debt) }
        } else if fullScanDebt?.onlyPathIDs != nil,
                  let since = [taken.debt?.since, taken.folders.values.min()].compactMap({ $0 }).min() {
            // Folders this scan could not read still lack what was owed before.
            fullScanDebt?.since = min(since, fullScanDebt?.since ?? since)
        }
        updateHasPendingRecentChanges()
        schedulePendingRecentChangeRefresh()
    }

    private func cancelScheduledRefreshes() {
        recentChangeTask?.cancel()
        recentChangeTask = nil
        scheduledRecentChangeRefreshAt = nil
        folderReadTask?.cancel()
        folderReadTask = nil
        cancelOwedFullScan()
    }

    private func cancelOwedFullScan() {
        owedFullScanTask?.cancel()
        owedFullScanTask = nil
        owedFullScanAt = nil
    }

    /// Seconds until the next full scan may start by itself, counted from the
    /// last attempt: a growing backoff after failures, a pause that keeps the
    /// cost low when a scan is owed, and otherwise the interval from Settings.
    private func fullScanWait(at now: Date = Date(), for debt: FullScanDebt? = nil) -> TimeInterval {
        guard var reference = lastFullScanAttemptAt ?? lastFullScanCompletedAt else { return 0 }
        if debt?.onlyPathIDs != nil, let lastFailedPathRetryAt {
            reference = max(reference, lastFailedPathRetryAt)
        }

        // A folder that failed while the others worked, or a scope Prunr may not
        // fully read, gains nothing from extra scans.
        let isWorthAnExtraScan = debt.map { $0.onlyPathIDs == nil || $0.watcherWasBlind } ?? false
        let interval = SettingsStore.shared.automaticFullScanInterval
        let pause: TimeInterval
        if consecutiveFailedFullScans > 0 {
            pause = failedScanBackoff(for: consecutiveFailedFullScans)
        } else if isWorthAnExtraScan, isPermissionConfirmedForProtectedTraversal {
            pause = min(interval, Self.owedScanPause(afterScanLasting: Self.lastFullScanDuration))
        } else {
            pause = interval
        }
        let remaining = pause - now.timeIntervalSince(reference)
        return remaining > 0 ? max(1, remaining) : 0
    }

    /// One hour, or longer when scans are slow: a 6-minute scan waits 3 h 20 min.
    static func owedScanPause(afterScanLasting duration: TimeInterval?) -> TimeInterval {
        max(minimumOwedScanPause, (duration ?? assumedFullScanDuration) / maxReadingShare)
    }

    func isWithinFullRescanCooldown(at now: Date = Date()) -> Bool {
        fullScanWait(at: now, for: fullScanDebt) > 0
    }

    /// Before the first scan has succeeded, setup asks the user to start it.
    private func scheduleOwedFullScan() {
        guard let debt = fullScanDebt, !noBaseline else { return }
        let settleDelay = min(
            Self.dirtyRootInitialDelay * pow(2, Double(dirtyRootConsecutiveCount)),
            Self.dirtyRootMaxDelay
        )
        let delay = max(settleDelay, debt.watcherWasBlind ? Self.watchGapScanDelay : 0, fullScanWait(for: debt))
        armOwedFullScan(in: delay, reason: debt.reason, requestedByUser: false)
    }

    /// Keeps a waiting timer unless the new one is due earlier, so repeated
    /// bursts cannot push the scan back.
    private func armOwedFullScan(in delay: TimeInterval, reason: String, requestedByUser: Bool) {
        let fireDate = Date().addingTimeInterval(delay)
        if let owedFullScanAt, owedFullScanAt <= fireDate.addingTimeInterval(1) { return }

        if owedFullScanTask != nil { recentChangeRefreshRescheduleCount += 1 }
        cancelOwedFullScan()
        owedFullScanAt = fireDate
        recentChangeRefreshScheduleCount += 1
        lastScheduledRecentChangeRefreshDelay = delay
        Logger.fsEvents.notice("Owed full scan in \(Int(delay))s: reason=\(reason, privacy: .public)")
        owedFullScanTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            guard !Task.isCancelled, let self else { return }
            self.owedFullScanTask = nil
            self.owedFullScanAt = nil
            if !requestedByUser, let since = self.fullScanDebt?.since,
               self.isBurstRunning(since: since, atMost: Self.maxBurstWaitForScan) {
                self.scheduleOwedFullScan()
            } else {
                await self.performOwedFullScan(requestedByUser: requestedByUser)
            }
        }
    }

    private func isBurstRunning(since: Date, atMost limit: TimeInterval) -> Bool {
        guard let lastBurstAt else { return false }
        let now = Date()
        return now.timeIntervalSince(lastBurstAt) < Self.burstQuietTime && now.timeIntervalSince(since) < limit
    }

    /// Someone waits for the answer, so this scan starts at once, or a few
    /// minutes after the last one ended. It still runs with background priority.
    private func startOwedFullScanForUser() {
        guard let debt = fullScanDebt, !noBaseline else { return }
        let canReadSomething = effectiveTrackedPaths(from: SettingsStore.shared.enabledTrackedPaths).contains {
            missingFolders[$0.id] == nil && debt.onlyPathIDs?.contains($0.id) != false
        }
        guard canReadSomething else { return }

        let sinceLastScan = lastFullScanCompletedAt.map { Date().timeIntervalSince($0) } ?? .infinity
        armOwedFullScan(in: max(0, Self.refreshRescanPause - sinceLastScan), reason: debt.reason, requestedByUser: true)
    }

    func performOwedFullScan(requestedByUser: Bool = false) async {
        guard let debt = fullScanDebt else { return }
        guard !isBusyWithInventory, !isProcessingRecentChanges,
              requestedByUser || fullScanWait(for: debt) == 0 else {
            scheduleOwedFullScan()
            return
        }
        let enabledPaths = effectiveTrackedPaths(from: SettingsStore.shared.enabledTrackedPaths)
        guard !enabledPaths.isEmpty else {
            dropOwedWork()
            return
        }

        if let failedPathIDs = debt.onlyPathIDs {
            _ = await retryFailedScanPaths(failedPathIDs, in: enabledPaths)
        } else {
            await loadInventory(isAutomatic: true)
        }
        notifyDirtyRefreshCycleCompleted(stillDirty: fullScanDebt != nil)
    }

    @MainActor
    func notifyDirtyRefreshCycleCompleted(stillDirty: Bool) {
        cancelOwedFullScan()
        if stillDirty {
            dirtyRootConsecutiveCount += 1
            scheduleOwedFullScan()
        } else {
            dirtyRootConsecutiveCount = 0
        }
    }

    // MARK: - Changed Folders

    private func enqueueChangedFolders(_ folders: Set<String>) {
        let now = Date()
        for folder in filteredRecentChangePaths(from: Set(folders.map { URL(fileURLWithPath: $0) })) {
            changedFolders[folder.path] = changedFolders[folder.path] ?? now
        }
        if changedFolders.count > FSEventsWatcher.RecentFolders.limit {
            let since = changedFolders.values.min() ?? now
            changedFolders.removeAll()
            oweFullScan(FullScanDebt(reason: "many-changed-folders", since: since))
        }
        updateHasPendingRecentChanges()
    }

    /// Seconds until the changed folders may be read: when the burst pauses, and
    /// not before the last read has paid for itself.
    private var folderReadWait: TimeInterval {
        guard let since = changedFolders.values.min() else { return 0 }
        let quiet = isBurstRunning(since: since, atMost: Self.maxBurstWaitForFolders) ? Self.burstQuietTime : 0
        guard let lastFolderRead else { return quiet }
        let nextAt = lastFolderRead.endedAt.addingTimeInterval(lastFolderRead.duration / Self.maxReadingShare)
        return max(quiet, nextAt.timeIntervalSinceNow)
    }

    private func scheduleFolderRead() {
        guard !changedFolders.isEmpty, folderReadTask == nil else { return }
        let delay = max(currentRecentChangeDebounce, folderReadWait)
        folderReadDelay = delay
        folderReadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            guard !Task.isCancelled, let self else { return }
            self.folderReadTask = nil
            if self.folderReadWait > 0 {
                self.scheduleFolderRead()
            } else {
                await self.performRecentChangeRefresh(includingFolders: true)
            }
        }
    }

    // MARK: - Watch Gaps

    /// The last moment up to which the saved list was complete, kept across launches.
    static var listCompleteThrough: Date? {
        get { watchDefaults.object(forKey: listCompleteThroughKey) as? Date }
        set { watchDefaults.set(newValue, forKey: listCompleteThroughKey) }
    }

    /// Runs every minute while the watcher is on, but writes only every five.
    func rememberListCompleteThrough(at now: Date = Date(), isWatching: Bool? = nil) {
        guard isWatching ?? (fileEventsWatcher?.isRunning == true), !noBaseline else { return }
        // A running scan holds the debt. Quitting before it ends must not lose it.
        guard !isLoading, !isReconciling, !isProcessingRecentChanges else { return }
        let date = incompleteSince ?? now
        if let saved = Self.listCompleteThrough, saved <= date, date.timeIntervalSince(saved) < 5 * 60 { return }
        Self.listCompleteThrough = date
    }

    /// Changes made while Prunr was not running never reach the watcher.
    private func oweFullScanAfterWatchGap() {
        guard !noBaseline, let lastScan = lastFullScanCompletedAt else { return }
        let completeThrough = max(Self.listCompleteThrough ?? lastScan, lastScan)
        guard Date().timeIntervalSince(completeThrough) > Self.watchGapThreshold else { return }
        oweFullScan(FullScanDebt(reason: "watch-gap", since: completeThrough, watcherWasBlind: true))
        scheduleOwedFullScan()
    }

    /// Notices tracked folders that went away (an unplugged drive, a renamed
    /// folder) or came back. Nobody watched them in between.
    func updateMissingFolders() async {
        guard !isCheckingMissingFolders else { return }
        isCheckingMissingFolders = true
        defer { isCheckingMissingFolders = false }

        let trackedPaths = effectiveTrackedPaths(from: SettingsStore.shared.enabledTrackedPaths)
        let roots = trackedPaths.map { (id: $0.id, path: $0.url.path) }
        let goneIDs = await Task.detached(priority: .utility) {
            Set(roots.filter { RecentChangeService.pathState(at: $0.path) == .gone }.map(\.id))
        }.value

        let previous = missingFolders
        var current: [UUID: (path: String, since: Date)] = [:]
        for trackedPath in trackedPaths where goneIDs.contains(trackedPath.id) {
            current[trackedPath.id] = previous[trackedPath.id] ?? (path: trackedPath.url.path, since: Date())
        }
        guard Set(current.keys) != Set(previous.keys) else { return }
        missingFolders = current
        guard !noBaseline else { return }

        let returnedIDs = trackedPaths.map(\.id).filter { previous[$0] != nil && current[$0] == nil }
        for (id, folder) in current.merging(previous, uniquingKeysWith: { now, _ in now }) {
            guard previous[id] == nil || returnedIDs.contains(id) else { continue }
            oweFullScan(FullScanDebt(
                reason: current[id] == nil ? "folder-returned" : "folder-missing",
                since: folder.since,
                watcherWasBlind: true,
                onlyPathIDs: trackedPaths.count > 1 ? [id] : nil
            ))
        }
        if !returnedIDs.isEmpty {
            // Attempts while the folder was gone must not delay the one that can work.
            consecutiveFailedFullScans = 0
            lastFullScanAttemptAt = lastFullScanCompletedAt
            lastFailedPathRetryAt = nil
            watchedPaths = []
            configureFileWatcherIfNeeded()
        }
        guard !isLoading, !isAutoScanning, !isReconciling else { return }
        scheduleOwedFullScan()
    }

    private func watcherURLs(for trackedPaths: [TrackedPath]) -> [URL] {
        realtimeWatchURLs(for: trackedPaths)
            .filter { candidate in
                let candidatePath = candidate.path
                return !watcherExcludedRoots().contains { excludedRoot in
                    let excludedPath = excludedRoot.path
                    return candidatePath == excludedPath || candidatePath.hasPrefix(excludedPath + "/")
                }
            }
    }

    private func watcherExcludedRoots() -> [URL] {
        PrunrInternalPaths.directoryURLs()
    }

    @MainActor
    private func armFileWatcherBeforeFullScanIfNeeded(for trackedPaths: [TrackedPath]) async {
        guard Self.enableAutomaticFileWatcher else { return }
        guard isPermissionConfirmedForProtectedTraversal else { return }

        let urls = watcherURLs(for: trackedPaths)
        guard !urls.isEmpty else { return }

        let watchedSignature = urls.map(\.path)
        if watchedSignature == watchedPaths,
           let watcher = fileEventsWatcher,
           watcher.isRunning {
            return
        }

        watchedPaths = watchedSignature
        await configureFileWatcher(with: urls)
    }

    func retryFailedScanPaths(_ failedPathIDs: Set<UUID>, in enabledPaths: [TrackedPath]) async -> Bool {
        let retryPaths = enabledPaths.filter { failedPathIDs.contains($0.id) }
        guard !retryPaths.isEmpty else {
            settleFailedPathDebt()
            return true
        }
        guard beginInventoryRefresh() else { return false }

        let snapshots: [UUID: Snapshot]
        do {
            snapshots = try await createBaselines(for: retryPaths, isFailedPathRetry: true, priority: .background) { _, _ in }
        } catch {
            endInventoryRefresh()
            return false
        }
        endInventoryRefresh()

        if snapshots.count == retryPaths.count {
            settleFailedPathDebt()
        }
        if isPopoverShown {
            await loadInventoryFromLatestSnapshot(refreshedAt: Date())
        } else {
            presentationStale = true
        }
        return true
    }

    /// Clears a debt for single folders. One for everything that arrived meanwhile stays.
    private func settleFailedPathDebt() {
        guard fullScanDebt?.onlyPathIDs != nil else { return }
        fullScanDebt = nil
        updateHasPendingRecentChanges()
    }

    private var isBusyWithInventory: Bool {
        isScopeChangeInProgress || isLoading || isInventoryRefreshInProgress || isAutoScanning || isReconciling
    }

    /// Applies the queued paths, whether or not a full scan is owed, and on
    /// request the changed folders. Returns false when they have to wait.
    @discardableResult
    func performRecentChangeRefresh(includingFolders: Bool = false) async -> Bool {
        guard !pendingRecentChangePaths.isEmpty || (includingFolders && !changedFolders.isEmpty) else {
            updateHasPendingRecentChanges()
            schedulePendingRecentChangeRefresh()
            return true
        }
        guard !isBusyWithInventory, !isProcessingRecentChanges else {
            schedulePendingRecentChangeRefresh()
            return false
        }

        let enabledPaths = effectiveTrackedPaths(from: SettingsStore.shared.enabledTrackedPaths)
        guard !enabledPaths.isEmpty else {
            dropOwedWork()
            return true
        }

        var changedPaths = pendingRecentChangePaths
        pendingRecentChangePaths.removeAll()
        let folders = includingFolders ? changedFolders : [:]
        if !folders.isEmpty {
            changedFolders.removeAll()
            // Reading the folder covers every path in it.
            let roots = FSEventsWatcher.RecentFolders.topmost(Set(folders.keys))
            changedPaths = changedPaths.filter { FSEventsWatcher.RecentFolders.folder(in: roots, covering: $0.path) == nil }
            changedPaths.formUnion(roots.map { URL(fileURLWithPath: $0, isDirectory: true) })
        }
        isProcessingRecentChanges = true
        defer {
            isProcessingRecentChanges = false
            updateHasPendingRecentChanges()
            schedulePendingRecentChangeRefresh()
        }
        await updateMissingFolders()

        // Route each changed path to the tracked path it falls under
        var pathsByTrackedPath: [UUID: (trackedPath: TrackedPath, urls: Set<URL>)] = [:]
        for url in changedPaths {
            let urlPath = url.standardizedFileURL.path
            // Find the most specific (longest) tracked root that contains this path
            var bestMatch: TrackedPath?
            var bestLength = 0
            for tp in enabledPaths {
                let root = tp.url.standardizedFileURL.path
                let rootWithSlash = root == "/" ? "/" : root + "/"
                if urlPath == root || urlPath.hasPrefix(rootWithSlash) {
                    if root.count > bestLength {
                        bestLength = root.count
                        bestMatch = tp
                    }
                }
            }
            // Everything in a missing folder looks deleted. The owed scan sorts it out.
            if let match = bestMatch, missingFolders[match.id] == nil {
                pathsByTrackedPath[match.id, default: (trackedPath: match, urls: [])].urls.insert(url)
            }
        }

        perfMeter.recordIncrementalRefresh(targets: changedPaths.count)

        var allDeltas: [DatabaseManager.JournalDeltaKey: Int64] = [:]
        var hadUpdate = false
        let clock = SuspendingClock()
        let startedAt = clock.now

        await Perf.measure("incremental-refresh", detail: "paths=\(changedPaths.count) roots=\(pathsByTrackedPath.count)") {
            for (_, entry) in pathsByTrackedPath {
                let result = await recentChangeService.refreshChangedPaths(entry.urls, trackedPath: entry.trackedPath)
                switch result {
                case .updated(let deltas):
                    hadUpdate = true
                    for (key, delta) in deltas where delta != 0 {
                        allDeltas[key, default: 0] += delta
                    }
                case .needsFullScan:
                    perfMeter.recordFullScanEscalation()
                    oweFullScan(FullScanDebt(
                        reason: "incremental-refresh-escalation",
                        since: folders.values.min() ?? Date()
                    ))
                case .noChanges:
                    break
                }
            }
        }

        let leftSomethingUnread = await recentChangeService.takeUnreadChanges()
        if let since = folders.values.min() {
            lastFolderRead = (endedAt: Date(), duration: startedAt.duration(to: clock.now) / .seconds(1))
            if leftSomethingUnread {
                oweFullScan(FullScanDebt(reason: "folder-read-failed", since: since))
            }
        }

        if hadUpdate {
            lastDetectedChangeAt = Date()
            // Reload inventory and drilldown index from DB ground truth: the
            // incremental refresh already updated every working-set table.
            if isPopoverShown {
                await loadInventoryFromLatestSnapshot(refreshedAt: Date())
                scheduleDrilldownRefill()
            } else {
                presentationStale = true
            }
        }
        return true
    }

    /// Creates or accumulates a growth story for incremental deltas.
    /// If a story already exists, adds the new delta to it; otherwise creates a fresh one.
    private func accumulateGrowthStory(
        existing: RecentGrowthStory?,
        category: GrowthCategory,
        delta: Int64,
        now: Date
    ) -> RecentGrowthStory? {
        let totalDelta = (existing?.deltaBytes ?? 0) + delta
        // Signed, and no floor: a category that nets to zero has no story, and
        // sub-floor movement stays in the header sum. The 1 MB floor is applied
        // at render time only.
        guard totalDelta != 0 else { return nil }

        if let existing {
            return RecentGrowthStory(
                category: category,
                subcategory: existing.subcategory,
                deltaBytes: totalDelta,
                startedAt: existing.startedAt,
                endedAt: now
            )
        }
        return RecentGrowthStory(
            category: category,
            subcategory: nil,
            deltaBytes: delta,
            startedAt: now,
            endedAt: now
        )
    }

    private var currentRecentChangeDebounce: TimeInterval {
        isUnderDiskPressure ? pressureRecentChangeDebounce : normalRecentChangeDebounce
    }

    private func schedulePendingRecentChangeRefresh() {
        scheduleOwedFullScan()
        scheduleFolderRead()
        guard !pendingRecentChangePaths.isEmpty, !isProcessingRecentChanges else { return }
        // A busy filesystem must not prevent a refresh forever: new batches join
        // the already-scheduled pass.
        guard recentChangeTask == nil else { return }

        let delay = currentRecentChangeDebounce
        recentChangeTaskGeneration += 1
        let generation = recentChangeTaskGeneration
        recentChangeRefreshScheduleCount += 1
        lastScheduledRecentChangeRefreshDelay = delay
        scheduledRecentChangeRefreshAt = Date().addingTimeInterval(delay)
        recentChangeTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            guard !Task.isCancelled else { return }
            guard recentChangeTaskGeneration == generation else { return }
            recentChangeTask = nil
            scheduledRecentChangeRefreshAt = nil
            recentChangeRefreshExecutionCount += 1
            await performRecentChangeRefresh()
        }
    }

    private func filteredRecentChangePaths(from changedPaths: Set<URL>) -> Set<URL> {
        let noiseFiltered = changedPaths.filter { url in
            !FSEventsNoiseFilter.shouldIgnore(url.path)
        }
        let ignoredRoots = Self.autoScanIgnoredRoots(bundleURL: Bundle.main.bundleURL)
        return Set(
            noiseFiltered
                .map(\.standardizedFileURL)
                .filter { !Self.isIgnoredByAutoScan(path: $0.path, ignoredRoots: ignoredRoots) }
        )
    }

    /// Persisted, because the pause it sets must also hold after a relaunch.
    static var lastFullScanDuration: TimeInterval? {
        get { watchDefaults.object(forKey: lastFullScanDurationKey) as? TimeInterval }
        set { watchDefaults.set(newValue, forKey: lastFullScanDurationKey) }
    }

    /// Only a complete scan may lower the known cost. A failed or stopped one
    /// that ran longer raises it.
    private func recordScanDuration(_ duration: Duration, isComplete: Bool) {
        let seconds = duration / .seconds(1)
        if isComplete || seconds > Self.lastFullScanDuration ?? 0 { Self.lastFullScanDuration = seconds }
    }

    private func recordFullScanAttempt(at date: Date = Date()) {
        lastFullScanAttemptAt = date
    }

    private func recordFullScanSuccess(at date: Date = Date()) {
        lastFullScanCompletedAt = date
        consecutiveFailedFullScans = 0
        perfMeter.recordScanOutcome(
            .success,
            consecutiveFailures: consecutiveFailedFullScans,
            lastAttemptAt: lastFullScanAttemptAt ?? date
        )
    }

    private func recordFullScanFailure(_ error: Error) {
        consecutiveFailedFullScans += 1
        if let scanError = error as? ScanError, case .permissionDenied = scanError {
            wasLastFullScanRefused = true
        } else {
            wasLastFullScanRefused = false
        }
        let delay = failedScanBackoff(for: consecutiveFailedFullScans)
        perfMeter.recordScanOutcome(
            .failed,
            consecutiveFailures: consecutiveFailedFullScans,
            errorCode: diagnosticErrorCode(for: error),
            lastAttemptAt: lastFullScanAttemptAt
        )
        Self.logger.notice(
            "Full scan failed; retrying no sooner than \(Int(delay))s (consecutive=\(self.consecutiveFailedFullScans))"
        )
    }

    private func recordFullScanCancellation() {
        perfMeter.recordScanOutcome(
            .cancelled,
            consecutiveFailures: consecutiveFailedFullScans,
            lastAttemptAt: lastFullScanAttemptAt
        )
    }

    private func diagnosticErrorCode(for error: Error) -> String {
        guard let scanError = error as? ScanError else {
            let nsError = error as NSError
            return "\(String(reflecting: type(of: error))).code=\(nsError.code)"
        }

        switch scanError {
        case .permissionDenied: return "ScanError.permissionDenied"
        case .invalidPath: return "ScanError.invalidPath"
        case .cancelled: return "ScanError.cancelled"
        case .stalled: return "ScanError.stalled"
        case .traversalFailed: return "ScanError.traversalFailed"
        case .unknown(let underlying):
            return "ScanError.unknown.code=\((underlying as NSError).code)"
        }
    }

    func failedScanBackoff(for consecutiveFailures: Int) -> TimeInterval {
        guard consecutiveFailures > 0 else { return 0 }
        return min(
            Self.failedFullScanInitialBackoff * pow(2, Double(consecutiveFailures - 1)),
            Self.failedFullScanMaximumBackoff
        )
    }

    private nonisolated func isScanCancellation(_ error: Error) -> Bool {
        if let scanError = error as? ScanError, case .cancelled = scanError {
            return true
        }
        return error is CancellationError
    }

    private func enqueuePendingRecentChangePaths(_ paths: Set<URL>, source: String) {
        guard !paths.isEmpty else { return }

        let projectedCount = pendingRecentChangePaths.count + paths.count
        guard projectedCount <= Self.maxPendingRecentChangePaths else {
            Logger.fsEvents.notice(
                "Pending recent-change path cap exceeded (\(projectedCount)); a full scan covers \(paths.count) dropped paths"
            )
            oweFullScan(FullScanDebt(reason: "pending-path cap overflow from \(source)", since: Date()))
            return
        }

        pendingRecentChangePaths.formUnion(paths)
        updateHasPendingRecentChanges()
    }

    func scheduleQueryPlannerOptimization() {
        let logger = Self.logger
        queryPlannerOptimizationTask = Task.detached(priority: .utility) {
            do {
                try await Perf.measure("query-planner-optimize") {
                    try await DatabaseManager.shared.optimizeQueryPlanner()
                }
            } catch {
                logger.error("Query planner optimize failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func scheduleDeferredAutoCleanup() {
        deferredAutoCleanupTask?.cancel()
        deferredAutoCleanupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(Int(Self.deferredCleanupDelay * 1000)))
            guard !Task.isCancelled else { return }
            await self.runDeferredAutoCleanupIfNeeded()
        }
    }

    private func runDeferredAutoCleanupIfNeeded() async {
        guard !isLoading, !isAutoScanning, !isInventoryRefreshInProgress, !isReconciling else {
            scheduleDeferredAutoCleanup()
            return
        }
        if let lastFullScanCompletedAt,
           Date().timeIntervalSince(lastFullScanCompletedAt) < Self.cleanupSkipAfterFullScanWindow {
            return
        }

        isCleaningUp = true
        defer { isCleaningUp = false }
        await DatabaseCleanupService.shared.performAutoCleanup()
    }

    private func beginInventoryRefresh() -> Bool {
        guard !isInventoryRefreshInProgress else { return false }
        isInventoryRefreshInProgress = true
        return true
    }

    private func endInventoryRefresh() {
        isInventoryRefreshInProgress = false
    }

    static func autoScanIgnoredRoots(bundleURL: URL) -> [URL] {
        var roots = PrunrInternalPaths.directoryURLs()
        roots.append(bundleURL.standardizedFileURL)
        return roots
    }

    static func isIgnoredByAutoScan(path: String, ignoredRoots: [URL]) -> Bool {
        ignoredRoots.contains { root in
            path == root.path || path.hasPrefix(root.path + "/")
        }
    }

    deinit {
        updateTimer?.invalidate()
        activityPulseTimer?.invalidate()
        recentChangeTask?.cancel()
        owedFullScanTask?.cancel()
        folderReadTask?.cancel()
        reconciliationBackstopTask?.cancel()
        deferredAutoCleanupTask?.cancel()
        reconciliationTask?.cancel()
        let watcher = fileEventsWatcher
        if let watcher {
            Task { @MainActor in
                watcher.stop()
            }
        }
    }
}
