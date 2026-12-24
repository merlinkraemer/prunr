import Foundation
import SwiftUI
import ServiceManagement
import OSLog

/// How the last finished check for updates ended. Sparkle itself keeps only a
/// date, which it also sets when a check fails.
struct UpdateCheckRecord: Codable, Equatable {
    enum Result: String, Codable {
        case found
        case upToDate
        case failed
        /// "Skip This Version" in the update window.
        case skipped
    }

    static let defaultsKey = "lastUpdateCheckResult"

    let installedBuild: String
    let result: Result
    /// The version that was found or skipped.
    let version: String?
    let checkedAt: Date

    /// A result from before an update says nothing about the build that runs now.
    static func stored(installedBuild: String, defaults: UserDefaults = .standard) -> UpdateCheckRecord? {
        guard let data = defaults.data(forKey: defaultsKey),
              let record = try? JSONDecoder().decode(UpdateCheckRecord.self, from: data),
              record.installedBuild == installedBuild else { return nil }
        return record
    }

    func store(defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    /// Sparkle reports "no update" as an error too (SUNoUpdateError).
    static func isFailedCheck(_ error: NSError) -> Bool {
        !(error.domain == "SUSparkleErrorDomain" && error.code == 1001)
    }

    /// `lastCheck` is Sparkle's own date, for checks without a stored result.
    static func statusText(
        record: UpdateCheckRecord?,
        lastCheck: Date?,
        isInReadOnlyPlace: Bool = false,
        format: (Date) -> String
    ) -> String {
        if isInReadOnlyPlace {
            return "Prunr can't update itself from here. Move it to Applications."
        }
        guard let record else {
            return lastCheck.map { "Last checked \(format($0))." } ?? "Not checked yet."
        }
        switch record.result {
        case .found:
            return record.version.map { "Version \($0) is available." } ?? "An update is available."
        case .upToDate:
            return "Up to date. Last checked \(format(record.checkedAt))."
        case .failed:
            return "Could not check for updates. Last tried \(format(record.checkedAt))."
        case .skipped:
            return record.version.map { "You skipped version \($0)." } ?? "You skipped an update."
        }
    }
}

/// Whether macOS starts Prunr at login. macOS holds the truth: the user can
/// change it in System Settings at any time.
enum LoginItemState: Equatable {
    case off
    case on
    /// Registered, but switched off or not yet allowed in System Settings.
    case blocked

    init(_ status: SMAppService.Status) {
        switch status {
        case .enabled: self = .on
        case .requiresApproval: self = .blocked
        default: self = .off
        }
    }
}

struct LoginItem {
    var state: @MainActor () -> LoginItemState
    var setEnabled: @MainActor (Bool) throws -> Void

    static let system = LoginItem(
        state: { LoginItemState(SMAppService.mainApp.status) },
        setEnabled: { enabled in
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        }
    )

    /// Tests must never add the test host to the login items.
    static let none = LoginItem(state: { .off }, setEnabled: { _ in })
}

/// Observable settings store managing user preferences via UserDefaults
@MainActor
@Observable
final class SettingsStore {
    static let shared = SettingsStore()
    private static let logger = Logger(subsystem: "com.prunr.app", category: "Settings")

    static let testSuiteName = "com.prunr.tests.settings"

    /// Under XCTest the app process is the test host: a throwaway suite, emptied
    /// at launch, keeps tests away from the owner's real tracked paths.
    private static let defaults: UserDefaults = {
        guard TestHost.isActive, let suite = UserDefaults(suiteName: testSuiteName) else { return .standard }
        suite.removePersistentDomain(forName: testSuiteName)
        return suite
    }()

    private static let testBasePath: String = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PrunrTestsHome", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }()

    static let defaultScanIgnoreNames: Set<String> = [
        ".DS_Store",
        ".localized",
        "Thumbs.db",
        "desktop.ini"
    ]

    // MARK: - Keys

    private enum Keys {
        static let trackedPaths = "trackedPaths"
        static let customBoundaries = "customBoundaries"
        static let customScanIgnores = "customScanIgnores"
        static let disabledPaths = "disabledPaths"
        static let disabledBoundaries = "disabledBoundaries"
        static let mainBasePath = "mainBasePath"
        static let selectedCommonPathIDs = "selectedCommonPathIDs"
        static let hasPendingScopeChanges = "hasPendingScopeChanges"
        static let categoryHistoryRetentionDays = "categoryHistoryRetentionDays"
        static let automaticFullScanIntervalHours = "automaticFullScanIntervalHours"
        static let automaticFullScanIntervalUserTouched = "automaticFullScanIntervalUserTouched"
        static let adaptiveFullScanIntervalApplied = "adaptiveFullScanIntervalApplied"
        static let legacyTrackingStartedAt = "trackingStartedAt"
        static let legacyLaunchAtLogin = "launchAtLogin"
    }

    // MARK: - Constants

    static let defaultCategoryHistoryRetentionDays = 30
    static let defaultAutomaticFullScanIntervalHours = 24
    static let automaticFullScanIntervalPresetHours = [24, 48, 72, 168, 336]

    // MARK: - Properties

    /// User-configured tracked paths (additional to defaults)
    var customTrackedPaths: [TrackedPath] {
        didSet { saveTrackedPaths() }
    }

    private(set) var availableCommonPaths: [TrackedPath]

    /// Main base directory for scanning
    var mainBasePath: String {
        didSet { Self.defaults.set(mainBasePath, forKey: Keys.mainBasePath) }
    }

    /// Selected common paths to include in scanning
    private var selectedCommonPathIDs: Set<String> {
        didSet { Self.defaults.set(Array(selectedCommonPathIDs), forKey: Keys.selectedCommonPathIDs) }
    }

    /// User-added boundary folder names
    var customBoundaries: [String] {
        didSet { saveCustomBoundaries() }
    }

    /// User-added scan ignore names
    var customScanIgnores: [String] {
        didSet { saveCustomScanIgnores() }
    }

    /// Disabled path IDs (for checkboxes)
    private var disabledPathIDs: Set<String> {
        didSet { Self.defaults.set(Array(disabledPathIDs), forKey: Keys.disabledPaths) }
    }

    /// Disabled boundary names
    private var disabledBoundaryNames: Set<String> {
        didSet { Self.defaults.set(Array(disabledBoundaryNames), forKey: Keys.disabledBoundaries) }
    }

    @ObservationIgnored
    var loginItem = TestHost.isActive ? LoginItem.none : .system

    /// What macOS said at the last look, see `refreshLoginItem`.
    private(set) var loginItemState = LoginItemState.off

    /// macOS refused the last change.
    private(set) var didLoginItemChangeFail = false

    var launchesAtLogin: Bool {
        loginItemState == .on
    }

    /// Why the switch does not do what the user wants, if there is a reason.
    var loginItemNote: String? {
        if loginItemState == .blocked {
            return "Turned off in System Settings. Turn Prunr on under Login Items."
        }
        return didLoginItemChangeFail ? "macOS did not accept this. Change it under Login Items." : nil
    }

    /// Scope changes pending apply/reset
    var hasPendingScopeChanges: Bool {
        didSet { Self.defaults.set(hasPendingScopeChanges, forKey: Keys.hasPendingScopeChanges) }
    }

    /// Category history retention period in days (default 30).
    ///
    /// Governs journal pruning only — never what the UI's fixed display window
    /// reports. Clamped to at least `GrowthJournalService.historyWindowDays` so
    /// retention can never truncate data that is still on screen.
    var categoryHistoryRetentionDays: Int {
        didSet {
            // Assigning inside didSet does not re-enter it, so persist `clamped`.
            let clamped = max(categoryHistoryRetentionDays, GrowthJournalService.historyWindowDays)
            if clamped != categoryHistoryRetentionDays {
                categoryHistoryRetentionDays = clamped
            }
            Self.defaults.set(clamped, forKey: Keys.categoryHistoryRetentionDays)
        }
    }

    /// Maximum time between periodic full rescans.
    var automaticFullScanIntervalHours: Int {
        didSet { Self.defaults.set(automaticFullScanIntervalHours, forKey: Keys.automaticFullScanIntervalHours) }
    }

    /// User changed the periodic rescan picker (stops one-shot adaptive updates).
    var automaticFullScanIntervalUserTouched: Bool {
        didSet {
            Self.defaults.set(automaticFullScanIntervalUserTouched, forKey: Keys.automaticFullScanIntervalUserTouched)
        }
    }

    /// After the first successful full scan, we may set `automaticFullScanIntervalHours` once from duration.
    var adaptiveFullScanIntervalApplied: Bool {
        didSet {
            Self.defaults.set(adaptiveFullScanIntervalApplied, forKey: Keys.adaptiveFullScanIntervalApplied)
        }
    }

    // MARK: - Computed Properties

    /// All tracked paths (defaults + custom)
    var allTrackedPaths: [TrackedPath] {
        [mainTrackedPath] + selectedCommonPaths + customTrackedPaths
    }

    var mainTrackedPath: TrackedPath {
        TrackedPath.mainBasePath(url: mainBaseURL)
    }

    var selectedCommonPaths: [TrackedPath] {
        availableCommonPaths.filter { selectedCommonPathIDs.contains($0.id.uuidString) }
    }

    var recommendedCommonPaths: [TrackedPath] {
        availableCommonPaths.filter(\.isRecommendedExtra)
    }

    var optionalCommonPaths: [TrackedPath] {
        availableCommonPaths.filter { !$0.isRecommendedExtra }
    }

    private var availableCommonPathIDStrings: Set<String> {
        Set(availableCommonPaths.map { $0.id.uuidString })
    }

    private var mainBaseURL: URL {
        URL(fileURLWithPath: mainBasePath, isDirectory: true)
    }

    /// Enabled tracked paths only
    var enabledTrackedPaths: [TrackedPath] {
        allTrackedPaths.filter { isPathEnabled($0) }
    }

    /// Enabled paths shown in overview path dropdown (exclude common paths)
    var enabledOverviewPaths: [TrackedPath] {
        enabledTrackedPaths.filter { !isCommonPath($0) }
    }

    /// All boundaries (standard + custom)
    var allBoundaries: Set<String> {
        BoundaryConfig.standardBoundaries.union(Set(customBoundaries))
    }

    /// All ignored file/folder names used during scan
    var allScanIgnoreNames: Set<String> {
        Self.defaultScanIgnoreNames.union(Set(customScanIgnores))
    }

    /// Enabled boundaries only
    var enabledBoundaries: Set<String> {
        allBoundaries.filter { isBoundaryEnabled($0) }
    }

    var automaticFullScanInterval: TimeInterval {
        TimeInterval(automaticFullScanIntervalHours * 60 * 60)
    }

    // MARK: - Init

    /// Older versions could add locations and switch them off. No control is left
    /// for that, and Settings promises that only the one folder is watched.
    static func dropExtraLocations(from defaults: UserDefaults) {
        for key in [Keys.trackedPaths, Keys.selectedCommonPathIDs, Keys.disabledPaths] {
            defaults.removeObject(forKey: key)
        }
    }

    private init() {
        Self.dropExtraLocations(from: Self.defaults)

        let home = FileManager.default.homeDirectoryForCurrentUser
        let defaultBasePath = TestHost.isActive ? Self.testBasePath : home.path

        // Load tracked paths
        if let data = Self.defaults.data(forKey: Keys.trackedPaths),
           let paths = try? JSONDecoder().decode([TrackedPath].self, from: data) {
            self.customTrackedPaths = paths
        } else {
            self.customTrackedPaths = []
        }

        let initialMainBasePath = Self.defaults.string(forKey: Keys.mainBasePath) ?? defaultBasePath
        self.mainBasePath = initialMainBasePath

        self.selectedCommonPathIDs = Set(Self.defaults.stringArray(forKey: Keys.selectedCommonPathIDs) ?? [])

        // Load custom boundaries
        self.customBoundaries = Self.defaults.stringArray(forKey: Keys.customBoundaries) ?? []

        // Load custom scan ignores
        self.customScanIgnores = Self.defaults.stringArray(forKey: Keys.customScanIgnores) ?? []

        // Load disabled paths
        self.disabledPathIDs = Set(Self.defaults.stringArray(forKey: Keys.disabledPaths) ?? [])

        // Load disabled boundaries
        self.disabledBoundaryNames = Set(Self.defaults.stringArray(forKey: Keys.disabledBoundaries) ?? [])

        self.hasPendingScopeChanges = Self.defaults.bool(forKey: Keys.hasPendingScopeChanges)

        // Load category history retention days (default 30)
        let savedRetentionDays = Self.defaults.integer(forKey: Keys.categoryHistoryRetentionDays)
        self.categoryHistoryRetentionDays = max(
            savedRetentionDays > 0 ? savedRetentionDays : Self.defaultCategoryHistoryRetentionDays,
            GrowthJournalService.historyWindowDays
        )

        let savedAutomaticFullScanHours = Self.defaults.integer(forKey: Keys.automaticFullScanIntervalHours)
        if Self.automaticFullScanIntervalPresetHours.contains(savedAutomaticFullScanHours) {
            self.automaticFullScanIntervalHours = savedAutomaticFullScanHours
        } else {
            self.automaticFullScanIntervalHours = Self.defaultAutomaticFullScanIntervalHours
        }

        self.automaticFullScanIntervalUserTouched = Self.defaults.bool(forKey: Keys.automaticFullScanIntervalUserTouched)
        self.adaptiveFullScanIntervalApplied = Self.defaults.bool(forKey: Keys.adaptiveFullScanIntervalApplied)
        self.availableCommonPaths = Self.loadAvailableCommonPaths(
            for: URL(fileURLWithPath: initialMainBasePath, isDirectory: true)
        )
        self.selectedCommonPathIDs.formIntersection(Set(self.availableCommonPaths.map { $0.id.uuidString }))

        Self.defaults.removeObject(forKey: Keys.legacyTrackingStartedAt)
        Self.defaults.removeObject(forKey: Keys.legacyLaunchAtLogin)
    }

    // MARK: - Launch at login

    func refreshLoginItem() {
        let state = loginItem.state()
        if state != loginItemState { didLoginItemChangeFail = false }
        loginItemState = state
    }

    func setLaunchesAtLogin(_ enabled: Bool) {
        do {
            try loginItem.setEnabled(enabled)
        } catch {
            Self.logger.error("Failed to update launch at login: \(error.localizedDescription, privacy: .public)")
        }
        loginItemState = loginItem.state()
        didLoginItemChangeFail = launchesAtLogin != enabled
    }

    /// Call when the user picks a preset in Settings (not for adaptive updates).
    func markAutomaticFullScanIntervalChosenByUser() {
        automaticFullScanIntervalUserTouched = true
    }

    /// After the first successful full scan, pick an interval from wall-clock duration unless the user already customized it.
    func applyAdaptiveFullScanIntervalIfNeeded(scanDuration: TimeInterval) {
        guard !automaticFullScanIntervalUserTouched else { return }
        guard !adaptiveFullScanIntervalApplied else { return }

        let hours = Self.recommendedFullScanIntervalHours(forScanDuration: scanDuration)
        adaptiveFullScanIntervalApplied = true
        automaticFullScanIntervalHours = hours
    }

    static func recommendedFullScanIntervalHours(forScanDuration seconds: TimeInterval) -> Int {
        switch seconds {
        case ..<300: 24
        case ..<1200: 48
        case ..<3600: 72
        default: 168
        }
    }

    // MARK: - Path Management

    func addTrackedPath(_ path: TrackedPath) {
        guard !allTrackedPaths.contains(where: { $0.url == path.url }) else { return }
        customTrackedPaths.append(path)
        markScopeChanged()
    }

    func removeTrackedPath(_ path: TrackedPath) {
        let beforeCount = customTrackedPaths.count
        customTrackedPaths.removeAll { $0.id == path.id }
        disabledPathIDs.remove(path.id.uuidString)
        if customTrackedPaths.count != beforeCount {
            markScopeChanged()
        }
    }

    func isPathEnabled(_ path: TrackedPath) -> Bool {
        !disabledPathIDs.contains(path.id.uuidString)
    }

    func setPathEnabled(_ path: TrackedPath, enabled: Bool) {
        let wasEnabled = isPathEnabled(path)
        guard wasEnabled != enabled else { return }

        if enabled {
            disabledPathIDs.remove(path.id.uuidString)
        } else {
            disabledPathIDs.insert(path.id.uuidString)
        }

        markScopeChanged()
    }

    func setMainBasePath(_ url: URL) {
        let standardizedURL = FolderChange.resolved(url)
        guard mainBasePath != standardizedURL.path else { return }
        mainBasePath = standardizedURL.path
        refreshAvailableCommonPaths(for: standardizedURL)

        let availableIDs = Set(availableCommonPaths.map { $0.id.uuidString })
        selectedCommonPathIDs = selectedCommonPathIDs.intersection(availableIDs)
        markScopeChanged()
    }

    func isCommonPathSelected(_ path: TrackedPath) -> Bool {
        selectedCommonPathIDs.contains(path.id.uuidString)
    }

    /// Whether this location is already included by the primary scan folder.
    /// Covered paths are not offered as extras because selecting them would have no
    /// effect while still requiring the user to rebuild their baseline.
    func isCoveredByMainScope(_ path: TrackedPath) -> Bool {
        let root = mainBaseURL.standardizedFileURL.path
        let candidate = path.url.standardizedFileURL.path

        if root == "/" { return true }
        return candidate == root || candidate.hasPrefix(root + "/")
    }

    func setCommonPathSelected(_ path: TrackedPath, selected: Bool) {
        guard !isCoveredByMainScope(path) else { return }
        let currentlySelected = selectedCommonPathIDs.contains(path.id.uuidString)
        guard currentlySelected != selected else { return }

        if selected {
            selectedCommonPathIDs.insert(path.id.uuidString)
        } else {
            selectedCommonPathIDs.remove(path.id.uuidString)
            disabledPathIDs.remove(path.id.uuidString)
        }

        markScopeChanged()
    }

    func applyRecommendedExtras(for baseURL: URL) {
        let standardizedBase = baseURL.standardizedFileURL.path
        var updatedSelection = selectedCommonPathIDs

        for path in recommendedCommonPaths {
            let candidate = path.url.standardizedFileURL.path
            let isCovered = candidate == standardizedBase
                || candidate.hasPrefix(standardizedBase == "/" ? "/" : standardizedBase + "/")

            if isCovered {
                updatedSelection.remove(path.id.uuidString)
                disabledPathIDs.remove(path.id.uuidString)
            } else {
                updatedSelection.insert(path.id.uuidString)
            }
        }

        guard updatedSelection != selectedCommonPathIDs else { return }
        selectedCommonPathIDs = updatedSelection
        markScopeChanged()
    }

    /// The history starts over with the current folder. Names that older versions
    /// could ignore go too: no control is left for them, and dropping them later
    /// would list files that were there all along as new growth.
    func clearPendingScopeChanges() {
        hasPendingScopeChanges = false
        if !customScanIgnores.isEmpty { customScanIgnores = [] }
    }

    func isCommonPath(_ path: TrackedPath) -> Bool {
        availableCommonPathIDStrings.contains(path.id.uuidString)
    }

    func addScanIgnore(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let lowered = trimmed.lowercased()
        let existing = allScanIgnoreNames.map { $0.lowercased() }
        guard !existing.contains(lowered) else { return }

        customScanIgnores.append(trimmed)
    }

    func removeScanIgnore(_ name: String) {
        customScanIgnores.removeAll { $0 == name }
    }

    // MARK: - Boundary Management

    func addBoundary(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !customBoundaries.contains(trimmed) else { return }
        customBoundaries.append(trimmed)
    }

    func removeBoundary(_ name: String) {
        customBoundaries.removeAll { $0 == name }
        disabledBoundaryNames.remove(name)
    }

    func isBoundaryEnabled(_ name: String) -> Bool {
        !disabledBoundaryNames.contains(name)
    }

    func setBoundaryEnabled(_ name: String, enabled: Bool) {
        if enabled {
            disabledBoundaryNames.remove(name)
        } else {
            disabledBoundaryNames.insert(name)
        }
    }

    // MARK: - Persistence

    private func saveTrackedPaths() {
        if let data = try? JSONEncoder().encode(customTrackedPaths) {
            Self.defaults.set(data, forKey: Keys.trackedPaths)
        }
    }

    private func saveCustomBoundaries() {
        Self.defaults.set(customBoundaries, forKey: Keys.customBoundaries)
    }

    private func saveCustomScanIgnores() {
        Self.defaults.set(customScanIgnores, forKey: Keys.customScanIgnores)
    }

    private func refreshAvailableCommonPaths(for baseURL: URL) {
        availableCommonPaths = Self.loadAvailableCommonPaths(for: baseURL)
    }

    private func markScopeChanged() {
        hasPendingScopeChanges = true
    }

    private static func loadAvailableCommonPaths(for baseURL: URL) -> [TrackedPath] {
        TrackedPath.commonPathPresets(baseDirectory: baseURL)
    }
}
