import SwiftUI
import AppKit
import ServiceManagement

extension Notification.Name {
    static let focusFeedback = Notification.Name("com.prunr.focusFeedback")
}

enum SettingsTab: Int, CaseIterable {
    case general = 0
    case folder = 1
    case feedback = 3
    case developer = 4

    var title: String {
        switch self {
        case .general: return "General"
        case .folder: return "Folder"
        case .feedback: return "Feedback"
        case .developer: return "Developer"
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gear"
        case .folder: return "folder"
        case .feedback: return "bubble.left"
        case .developer: return "hammer"
        }
    }

    var toolbarIdentifier: NSToolbarItem.Identifier {
        NSToolbarItem.Identifier("settings.tab.\(rawValue)")
    }

    static func from(toolbarIdentifier identifier: NSToolbarItem.Identifier) -> SettingsTab? {
        allCases.first { $0.toolbarIdentifier == identifier }
    }

    static func visibleTabs(devMode: Bool) -> [SettingsTab] {
        devMode ? allCases : allCases.filter { $0 != .developer }
    }

    static func restored(rawValue: Int, devMode: Bool) -> SettingsTab {
        let legacyScanRules = 2
        let tab = rawValue == legacyScanRules ? .folder : (SettingsTab(rawValue: rawValue) ?? .general)
        return visibleTabs(devMode: devMode).contains(tab) ? tab : .general
    }
}

@MainActor
@Observable
final class SettingsSelectionModel {
    var tab: SettingsTab {
        didSet { UserDefaults.standard.set(tab.rawValue, forKey: "settingsSelectedTab") }
    }

    convenience init() {
        self.init(devMode: DevMode.shared.isEnabled)
    }

    init(devMode: Bool) {
        tab = SettingsTab.restored(
            rawValue: UserDefaults.standard.integer(forKey: "settingsSelectedTab"),
            devMode: devMode
        )
    }
}

/// The feedback form's contents. They outlive the tab and the window, so a
/// half-written message is still there after looking something up.
@MainActor
@Observable
final class FeedbackDraft {
    typealias Sender = (_ message: String, _ email: String, _ diagnostics: Data) async throws -> Void

    var message = "" {
        didSet { if message != oldValue { clearNotice() } }
    }
    var email = "" {
        didSet { if email != oldValue { clearNotice() } }
    }
    private(set) var notice = ""
    private(set) var noticeIsError = false
    private(set) var isSending = false

    var canSend: Bool {
        !isSending && !trimmedMessage.isEmpty
    }

    private var trimmedMessage: String {
        message.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func send(diagnostics: Data?, using sender: Sender) async {
        guard canSend else { return }
        guard let diagnostics else {
            show("Could not prepare diagnostics. Show the report in Finder and send it manually.", isError: true)
            return
        }

        let sentMessage = trimmedMessage
        isSending = true
        clearNotice()
        do {
            try await sender(sentMessage, email.trimmingCharacters(in: .whitespacesAndNewlines), diagnostics)
            // Keep what was typed while the message was on its way.
            if trimmedMessage == sentMessage { message = "" }
            show("Feedback sent. Thank you.", isError: false)
        } catch {
            show(FeedbackServiceError.userFacingMessage(for: error), isError: true)
        }
        isSending = false
    }

    private func show(_ text: String, isError: Bool) {
        notice = text
        noticeIsError = isError
    }

    private func clearNotice() {
        show("", isError: false)
    }
}

struct SettingsView: View {
    @State private var settingsStore = SettingsStore.shared
    @State private var devMode = DevMode.shared
    let selection: SettingsSelectionModel
    let feedback: FeedbackDraft
    @State private var isApplyingScopeChanges = false

    private var shownTab: SettingsTab {
        SettingsTab.visibleTabs(devMode: devMode.isEnabled).contains(selection.tab) ? selection.tab : .general
    }

    var body: some View {
        Group {
            switch shownTab {
            case .general:
                GeneralSettingsTab(settingsStore: settingsStore)
            case .folder:
                FolderSettingsTab(settingsStore: settingsStore, isApplyingScopeChanges: $isApplyingScopeChanges)
            case .feedback:
                FeedbackSettingsTab(draft: feedback)
            case .developer:
                DeveloperSettingsTab()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frame(width: 560, height: 480)
        .disabled(isApplyingScopeChanges)
    }
}

/// What the Folder tab says while the space outside the folder is unknown.
enum OutsideFolderNote {
    /// Nil when the sizes are complete and the number can be shown.
    static func text(
        isScanning: Bool,
        hasFinishedScan: Bool,
        hasInventory: Bool,
        isInventoryLoading: Bool
    ) -> String? {
        guard hasFinishedScan else { return "Known after the first scan." }
        if isScanning { return "Known after this scan." }
        if hasInventory { return nil }
        return isInventoryLoading ? "Loading…" : "Known after the next scan."
    }
}

private struct SettingsRow<Trailing: View>: View {
    let title: String
    var detail: String? = nil
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
    }
}

private enum SettingsDates {
    static func relative(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
    }

    static func watchingSince(feed: ChangeFeedResult?) -> Date? {
        feed?.feed?.watchingSince ?? HistoryStart.stored()
    }
}

// MARK: - General

private struct GeneralSettingsTab: View {
    let settingsStore: SettingsStore
    @State private var manager = MenuBarManager.shared
    @State private var launchesAtLogin = false
    @State private var checksAutomatically = MenuBarManager.shared?.automaticallyChecksForUpdates ?? false
    @State private var showClearHistoryConfirmation = false
    @State private var isClearingHistory = false

    /// A login item on a disk image is gone after the next restart.
    private var cannotLaunchAtLoginFromHere: Bool {
        AppLocation.isReadOnly && !launchesAtLogin
    }

    private var isUpdaterAvailable: Bool {
        manager?.isUpdaterAvailable == true
    }

    private var versionText: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "Prunr \(short) (\(build))"
    }

    private var updateStatusText: String? {
        guard isUpdaterAvailable, let manager else { return nil }
        return UpdateCheckRecord.statusText(
            record: manager.lastUpdateCheck,
            lastCheck: manager.lastUpdateCheckDate,
            isInReadOnlyPlace: AppLocation.isReadOnly,
            format: SettingsDates.relative
        )
    }

    var body: some View {
        Form {
            Section("Startup") {
                Toggle("Launch Prunr at login", isOn: $launchesAtLogin)
                    .toggleStyle(.switch)
                    .onChange(of: launchesAtLogin) { _, enabled in
                        guard enabled != settingsStore.launchesAtLogin else { return }
                        settingsStore.setLaunchesAtLogin(enabled)
                        launchesAtLogin = settingsStore.launchesAtLogin
                    }
                    .disabled(cannotLaunchAtLoginFromHere)

                if cannotLaunchAtLoginFromHere {
                    Text("Move Prunr to Applications first.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let note = settingsStore.loginItemNote {
                    HStack(spacing: 12) {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button("Open Login Items") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    }
                }
            }

            Section("Updates") {
                if isUpdaterAvailable {
                    Toggle("Check for updates automatically", isOn: $checksAutomatically)
                        .toggleStyle(.switch)
                        .onChange(of: checksAutomatically) { _, enabled in
                            manager?.automaticallyChecksForUpdates = enabled
                        }
                }

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(versionText)
                            .onTapGesture {
                                if NSEvent.modifierFlags.contains(.option) {
                                    DevMode.shared.toggle()
                                }
                            }
                        if let updateStatusText {
                            Text(updateStatusText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 8)
                    if isUpdaterAvailable {
                        Button("Check Now") {
                            manager?.checkForUpdates()
                        }
                    }
                }
            }

            Section("History") {
                SettingsRow(
                    title: "Clear history",
                    detail: "Prunr keeps \(GrowthJournalService.historyWindowDays) days of changes. Clearing empties the list; new changes show up as they happen."
                ) {
                    Button(isClearingHistory ? "Clearing…" : "Clear…") {
                        showClearHistoryConfirmation = true
                    }
                    .disabled(isClearingHistory)
                }
            }
        }
        .formStyle(.grouped)
        .hiddenScrollIndicators()
        .onAppear {
            checksAutomatically = manager?.automaticallyChecksForUpdates ?? false
            refreshLoginItem()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshLoginItem()
        }
        .confirmationDialog(
            "Clear history?",
            isPresented: $showClearHistoryConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear", role: .destructive) {
                clearHistory()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The list starts empty.")
        }
    }

    private func refreshLoginItem() {
        settingsStore.refreshLoginItem()
        launchesAtLogin = settingsStore.launchesAtLogin
    }

    private func clearHistory() {
        isClearingHistory = true

        Task {
            if let manager {
                await manager.clearHistory()
            } else {
                try? await BaselineService.shared.clearHistory()
            }
            isClearingHistory = false
        }
    }
}

// MARK: - Folder

private struct FolderSettingsTab: View {
    @Bindable var settingsStore: SettingsStore
    @State private var manager = MenuBarManager.shared
    @State private var baselineService = BaselineService.shared
    @State private var scanService = ScanService.shared
    @State private var permissionsService = PermissionsService.shared
    @State private var showingBasePathPicker = false
    @Binding var isApplyingScopeChanges: Bool
    /// Picked but not applied; closing Settings forgets it.
    @State private var pendingFolder: URL? = nil
    /// Why the folder picked last cannot be watched.
    @State private var folderRefusal: String? = nil
    @State private var didApplyFail = false
    @State private var showApplyConfirmation = false
    @State private var showingAppliedNotice = false
    @State private var applyStatusText = ""
    @State private var hasRequiredScanAccess: Bool? = nil
    @State private var needsFullDiskAccess = true
    @State private var isInventoryLoading = true
    @State private var blockedScanAccessLocations: [String] = []
    @State private var permissionRefreshTask: Task<Void, Never>? = nil

    private var isScanInProgress: Bool {
        scanService.isScanning
    }

    private var folder: ScanFolderName {
        ScanFolderName(path: settingsStore.mainBasePath)
    }

    private var shownFolder: ScanFolderName {
        ScanFolderName(path: pendingFolder?.path ?? settingsStore.mainBasePath)
    }

    private var hasFolderToApply: Bool {
        pendingFolder != nil || settingsStore.hasPendingScopeChanges
    }

    private var applyBarText: String {
        if isScanInProgress {
            return "Apply is available when the current scan finishes."
        }
        if didApplyFail {
            return "The folder was not changed. Try again in a moment."
        }
        return "Changing the folder starts your history over."
    }

    private var accessDetail: String {
        if !needsFullDiskAccess { return "Prunr can read \(folder.phrase) without it." }
        guard hasRequiredScanAccess == false else {
            return "Lets Prunr see Mail, Messages and Safari data in \(folder.phrase)."
        }
        guard !blockedScanAccessLocations.isEmpty else {
            return "Needed to see Mail, Messages and Safari data in \(folder.phrase)."
        }
        return "Still blocked: \(blockedScanAccessLocations.prefix(4).joined(separator: ", "))"
    }

    private var outsideFolderNote: String? {
        OutsideFolderNote.text(
            isScanning: manager?.isLoading == true && manager?.isAutoScanning == false,
            hasFinishedScan: manager?.noBaseline == false,
            hasInventory: manager?.hasDisplayableInventory == true,
            isInventoryLoading: isInventoryLoading
        )
    }

    private var outsideFolderBytes: Int64 {
        guard let manager else { return 0 }
        let inside = manager.sortedCategories.reduce(Int64(0)) { $0 + $1.currentSizeBytes }
        return max(0, manager.usedBytes - inside)
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                if isScanInProgress {
                    scanActivityBanner
                }

                Form {
                    Section {
                        HStack(spacing: 10) {
                            Image(systemName: shownFolder.isHome ? "house.fill" : "folder.fill")
                                .foregroundStyle(.blue)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(shownFolder.title)
                                Text(shownFolder.displayPath)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            Spacer(minLength: 8)

                            Button("Change…") {
                                showingBasePathPicker = true
                            }
                            .disabled(isScanInProgress)
                        }

                        if let folderRefusal {
                            Text(folderRefusal)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } header: {
                        Text("Folder")
                    } footer: {
                        Text("Prunr lists what grows inside this folder. Changing it starts the history over.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Section("Access") {
                        SettingsRow(title: "Full Disk Access", detail: accessDetail) {
                            switch hasRequiredScanAccess {
                            case true? where !needsFullDiskAccess:
                                Text("Not needed")
                                    .foregroundStyle(.secondary)
                            case true?:
                                Label("Granted", systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            case false?:
                                Button("Open System Settings") {
                                    openScanAccessSettings()
                                }
                                .buttonStyle(.borderedProminent)
                            case nil:
                                EmptyView()
                            }
                        }
                    }

                    Section("Not measured") {
                        if let outsideFolderNote {
                            Text(outsideFolderNote)
                                .foregroundStyle(.secondary)
                        } else if outsideFolderBytes > 0 {
                            SettingsRow(
                                title: "\(formattedBytes(outsideFolderBytes)) outside \(folder.phrase)",
                                detail: "Shown as the last row in Categories."
                            ) {
                                Text("System, apps, other users")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Text("Everything on this disk is inside \(folder.phrase).")
                        }
                    }
                }
                .formStyle(.grouped)
                .hiddenScrollIndicators()

                if hasFolderToApply && !isApplyingScopeChanges {
                    Divider()

                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)

                        Text(applyBarText)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Spacer()

                        if pendingFolder != nil {
                            Button("Cancel") {
                                discardPendingFolder()
                            }
                        }

                        Button("Apply") {
                            showApplyConfirmation = true
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isScanInProgress)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.orange.opacity(0.08))
                }

                if showingAppliedNotice {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("Folder changed. History starts over.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }
            .disabled(isApplyingScopeChanges)

            if isApplyingScopeChanges {
                applyingOverlay
            }
        }
        .fileImporter(
            isPresented: $showingBasePathPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                let currentPath = settingsStore.mainBasePath
                folderRefusal = FolderChange.refusal(picked: url, currentPath: currentPath)
                pendingFolder = folderRefusal == nil ? FolderChange.pending(picked: url, currentPath: currentPath) : nil
                didApplyFail = false
            }
        }
        .confirmationDialog(
            "Change the folder?",
            isPresented: $showApplyConfirmation,
            titleVisibility: .visible
        ) {
            Button("Change and Start Over", role: .destructive) {
                applyFolderChange()
            }
            Button("Cancel", role: .cancel) {
                discardPendingFolder()
            }
        } message: {
            Text("Changing the folder starts your history over.")
        }
        .onAppear {
            refreshScanAccess()
        }
        .task {
            // After a restart only the panel has loaded the sizes so far.
            if let manager, !manager.noBaseline, !manager.hasDisplayableInventory {
                _ = await manager.loadQuickInventory()
            }
            isInventoryLoading = false
        }
        .onDisappear {
            permissionRefreshTask?.cancel()
        }
        .onChange(of: settingsStore.enabledTrackedPaths) { _, _ in
            refreshScanAccess()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshScanAccess()
        }
    }

    private var scanActivityBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .font(.system(size: 11))
            Text("Scan running. You can change the folder when it finishes.")
                .font(.system(size: 11))
            Spacer()
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private var applyingOverlay: some View {
        ZStack {
            Color.black.opacity(0.08)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.blue)

                    Text("Starting over")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)

                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                Divider()

                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.large)

                    Text(applyStatusText.isEmpty ? "Clearing the old history." : applyStatusText)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 240)

                    Text("Run a new scan from the menu bar to start watching.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 240)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .frame(maxWidth: 320)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(nsColor: .windowBackgroundColor))
                    .shadow(radius: 8)
            )
            .padding(20)
        }
    }

    private func discardPendingFolder() {
        pendingFolder = nil
        didApplyFail = false
    }

    private func applyFolderChange() {
        isApplyingScopeChanges = true
        didApplyFail = false
        applyStatusText = "Clearing the old history."

        Task {
            if (try? await performFolderChange()) != nil {
                pendingFolder = nil
                showingAppliedNotice = true
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    showingAppliedNotice = false
                }
            } else {
                didApplyFail = true
            }
            isApplyingScopeChanges = false
        }
    }

    private func performFolderChange() async throws {
        if let manager {
            applyStatusText = "Switching folders."
            try await manager.applyScopeChanges(newFolder: pendingFolder)
        } else {
            await scanService.cancelScan()
            try await baselineService.resetBaseline()
            if let pendingFolder {
                settingsStore.setMainBasePath(pendingFolder)
            }
            settingsStore.clearPendingScopeChanges()
            applyStatusText = "Cleaning up."
            await DatabaseCleanupService.shared.performAutoCleanup()
        }
    }

    private func refreshScanAccess() {
        let roots = settingsStore.enabledTrackedPaths.map(\.url.standardizedFileURL)
        permissionRefreshTask?.cancel()
        permissionRefreshTask = Task {
            let report = await permissionsService.evaluateScanScopeAccessAsync(scanRootURLs: roots)
            guard !Task.isCancelled else { return }
            hasRequiredScanAccess = report.isGranted
            needsFullDiskAccess = report.needsFullDiskAccess
            blockedScanAccessLocations = report.blockedLocations
        }
    }

    private func openScanAccessSettings() {
        Task { await permissionsService.requestFullDiskAccess() }
    }
}

// MARK: - Feedback

private struct FeedbackSettingsTab: View {
    @Bindable var draft: FeedbackDraft
    @State private var diagnosticsNotice = ""
    @FocusState private var feedbackFocused: Bool

    var body: some View {
        Form {
            Section("Send Feedback") {
                Text("Prunr is in alpha, and your feedback helps shape it. Tell us what’s working, what isn’t, or what you’d love to see.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextEditor(text: $draft.message)
                    .focused($feedbackFocused)
                    .frame(minHeight: 110)
                    .accessibilityLabel("Feedback message")

                TextField("Email for a reply (optional)", text: $draft.email)
                    .textFieldStyle(.roundedBorder)

                Button {
                    sendFeedback()
                } label: {
                    HStack(spacing: 8) {
                        if draft.isSending {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "paperplane")
                        }
                        Text(draft.isSending ? "Sending…" : "Send Feedback")
                    }
                }
                .disabled(!draft.canSend)

                if !draft.notice.isEmpty {
                    Text(draft.notice)
                        .font(.caption)
                        .foregroundStyle(draft.noticeIsError ? .red : .green)
                }
            }

            Section {
                Button("Show Diagnostics Report in Finder") {
                    let url = MenuBarManager.shared?.generateDiagnosticsReport()
                    diagnosticsNotice = url == nil ? "Could not write the diagnostics report." : ""
                }
                .buttonStyle(.link)

                Text(diagnosticsNotice.isEmpty
                     ? "A diagnostics report is attached to your feedback automatically."
                     : diagnosticsNotice)
                    .font(.caption)
                    .foregroundStyle(diagnosticsNotice.isEmpty ? .secondary : Color.red)
            }
        }
        .formStyle(.grouped)
        .hiddenScrollIndicators()
        .onReceive(NotificationCenter.default.publisher(for: .focusFeedback)) { _ in
            feedbackFocused = true
        }
    }

    private func sendFeedback() {
        let diagnostics = MenuBarManager.shared?.prepareDiagnosticsAttachment()
        Task {
            await draft.send(diagnostics: diagnostics) { message, email, diagnostics in
                try await FeedbackService.send(message: message, email: email, diagnostics: diagnostics)
            }
        }
    }
}

// MARK: - Developer

private struct DeveloperSettingsTab: View {
    @State private var devMode = DevMode.shared
    @State private var manager = MenuBarManager.shared
    @State private var scanService = ScanService.shared
    @State private var perfLogging = PerfLogging.isEnabled()
    @State private var isCompacting = false
    @State private var databaseNotice = ""
    @State private var diagnosticsNotice = ""
    @State private var databaseBytes: Int64? = nil

    private var databaseURL: URL? {
        DatabaseManager.shared.databasePath.map { URL(fileURLWithPath: $0) }
    }

    private var databaseDetail: String {
        guard let databaseURL else { return "Not open" }
        let folder = ScanFolderName(path: databaseURL.deletingLastPathComponent().path).displayPath
        guard let databaseBytes else { return folder }
        return "\(folder) · \(formattedBytes(databaseBytes))"
    }

    private var watchingSinceText: String {
        guard let since = SettingsDates.watchingSince(feed: manager?.changeFeed) else { return "Not started" }
        return EpisodeBuilder.watchingSinceLabel(since, calendar: .current)
    }

    private var lastFullScanText: String {
        guard let date = manager?.lastFullScanCompletedAt else { return "No full scan yet" }
        return "Last full scan \(SettingsDates.relative(date))"
    }

    private var isScanBusy: Bool {
        scanService.isScanning || manager?.isLoading == true || manager?.isAutoScanning == true
    }

    var body: some View {
        Form {
            Section {
                Picker("Show in panel", selection: $devMode.panelPreview) {
                    ForEach(PanelPreview.allCases) { preview in
                        Text(preview.title).tag(preview)
                    }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Panel preview")
            } footer: {
                Text("Overrides what the panel shows until you pick Live or quit. No data is touched.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Storage balance header", isOn: Binding(
                    get: { devMode.showsBalanceHeader },
                    set: { devMode.setShowsBalanceHeader($0) }
                ))
                .toggleStyle(.switch)
            } header: {
                Text("Experiments")
            } footer: {
                Text("Replaces This week with used storage that follows the scrolled date.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Data") {
                SettingsRow(title: "History start", detail: watchingSinceText) {
                    Button("Reset") {
                        HistoryStart.reset()
                        Task { await manager?.refreshChangeFeed() }
                    }
                }

                SettingsRow(title: "Full scan", detail: lastFullScanText) {
                    Button("Scan Now") {
                        Task { _ = await manager?.loadInventory() }
                    }
                    .disabled(isScanBusy)
                }

                SettingsRow(title: "Database", detail: databaseNotice.isEmpty ? databaseDetail : databaseNotice) {
                    HStack(spacing: 8) {
                        Button(isCompacting ? "Compacting…" : "Compact") {
                            compactDatabase()
                        }
                        .disabled(isCompacting)

                        Button("Show in Finder") {
                            if let databaseURL {
                                NSWorkspace.shared.activateFileViewerSelecting([databaseURL])
                            }
                        }
                        .disabled(databaseURL == nil)
                    }
                }
            }

            Section("Diagnostics") {
                Toggle("Perf logging", isOn: $perfLogging)
                    .toggleStyle(.switch)
                    .onChange(of: perfLogging) { _, enabled in
                        PerfLogging.setEnabled(enabled)
                    }

                SettingsRow(title: "Diagnostics report", detail: diagnosticsNotice.isEmpty ? nil : diagnosticsNotice) {
                    HStack(spacing: 8) {
                        Button("Copy") {
                            copyDiagnostics()
                        }
                        Button("Show Log") {
                            _ = manager?.generateDiagnosticsReport()
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .hiddenScrollIndicators()
        .onAppear {
            refreshDatabaseSize()
        }
    }

    private func refreshDatabaseSize() {
        guard let path = databaseURL?.path else {
            databaseBytes = nil
            return
        }
        databaseBytes = [path, path + "-wal"].reduce(Int64(0)) { total, filePath in
            let size = (try? FileManager.default.attributesOfItem(atPath: filePath)[.size] as? Int64) ?? 0
            return total + size
        }
    }

    private func compactDatabase() {
        isCompacting = true
        databaseNotice = ""

        Task {
            do {
                let report = try await DatabaseCleanupService.shared.compactDatabaseNow()
                let reclaimed = max(0, report.dbBytesBefore - report.dbBytesAfter)
                    + max(0, report.walBytesBefore - report.walBytesAfter)
                databaseNotice = "Reclaimed \(formattedBytes(reclaimed))."
            } catch {
                databaseNotice = error.localizedDescription
            }
            refreshDatabaseSize()
            isCompacting = false
        }
    }

    private func copyDiagnostics() {
        guard let data = manager?.prepareDiagnosticsAttachment() else {
            diagnosticsNotice = "Could not write the diagnostics report."
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(String(decoding: data, as: UTF8.self), forType: .string)
        diagnosticsNotice = "Copied to the clipboard."
    }
}

#Preview {
    SettingsView(selection: SettingsSelectionModel(), feedback: FeedbackDraft())
}
