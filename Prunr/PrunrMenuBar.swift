import AppKit
import Darwin
import Sparkle

// MARK: - Pure AppKit Entry Point
//
// IMPORTANT: We do NOT use SwiftUI's `App` protocol here.
//
// The SwiftUI `App` protocol always creates at least one NSHostingView per Scene
// (WindowGroup, Settings). Even an EmptyView WindowGroup creates an NSHostingView
// that participates in the Core Animation display cycle. When @Observable properties
// on MenuBarManager change (from background scans, watcher callbacks, timer updates),
// SwiftUI's observation system invalidates ALL hosting views, causing continuous
// layout passes on every CA frame (~17% idle CPU).
//
// By using a pure AppKit AppDelegate, we avoid creating ANY SwiftUI hosting views
// until the user explicitly opens the dropdown panel. MenuBarManager creates its
// panel's NSHostingView lazily on first show. Settings is opened via openSettings()
// which creates a programmatic NSWindow with NSHostingController<SettingsView>.

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let menuBarManager = MenuBarManager()
    private var updaterController: SPUStandardUpdaterController?
    private var sparkleUpdateObserver: SparkleUpdateObserver?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Handle headless CLI commands (stress-scan, e2e, etc.)
        if let exitCode = HeadlessCommandRouter.runIfNeeded(arguments: Array(CommandLine.arguments.dropFirst())) {
            Darwin.exit(exitCode)
        }

        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = MainMenu.make()
        configureUpdaterIfPossible()

        menuBarManager.setDatabaseOpening(true)
        Task { @MainActor [menuBarManager] in
            // First the question: after Quit an older copy keeps running.
            guard !AppLocation.isReadOnly || Self.continuesFromReadOnlyPlace() else {
                NSApp.terminate(nil)
                return
            }
            // Two copies would write the same database.
            await Self.quitOlderCopies()

            let failure = await Task.detached(priority: .userInitiated) { () -> (any Error)? in
                do {
                    try DatabaseManager.shared.initialize()
                    return nil
                } catch {
                    return error
                }
            }.value

            if let failure {
                let alert = NSAlert()
                alert.messageText = "Prunr could not start"
                alert.informativeText = DatabaseManager.startupFailureText(failure, freeBytes: DiskFull.freeBytes())
                alert.alertStyle = .critical
                alert.addButton(withTitle: "Quit")
                NSApp.activate()
                alert.runModal()
                NSApp.terminate(nil)
                return
            }

            menuBarManager.setDatabaseOpening(false)
            Task { @MainActor in
                await menuBarManager.configureMonitoringOnLaunch()
                await Self.openPanelOnFirstLaunch(menuBarManager)
            }
            menuBarManager.scheduleQueryPlannerOptimization()
            Task.detached(priority: .utility) {
                await DatabaseCleanupService.shared.performStartupMaintenance()
            }
        }
    }

    /// Opening the app while it already runs is what people do when they cannot
    /// find it in the menu bar. AppKit's own flag may count the menu bar item.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let hasOpenWindow = sender.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) }
        guard !hasOpenWindow else { return true }

        menuBarManager.showPopover()
        if !menuBarManager.isPopoverShown {
            menuBarManager.openSettings()
        }
        return false
    }

    /// Prunr cannot update itself on a disk image, or in the read-only place macOS
    /// runs a downloaded app from. Only says so, never moves or copies the app.
    private static func continuesFromReadOnlyPlace() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Move Prunr to Applications"
        alert.informativeText = "Prunr can't update itself from here. Quit, drag it to the Applications folder and open it there."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Asks older copies of this app to quit and waits a moment until they are
    /// gone. One that stays is left alone.
    private static func quitOlderCopies() async {
        guard !TestHost.isActive, let bundleID = Bundle.main.bundleIdentifier else { return }

        let own = NSRunningApplication.current
        let ownCopy = RunningCopy(processID: own.processIdentifier, launchDate: own.launchDate)
        let older = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter {
            RunningCopy(processID: $0.processIdentifier, launchDate: $0.launchDate).isOlder(than: ownCopy)
        }
        for copy in older {
            copy.terminate()
        }
        for _ in 0..<50 where older.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Right after launch the menu bar item may not be on screen yet, so the
    /// panel gets a few tries. Without success the next launch tries again.
    private static func openPanelOnFirstLaunch(_ menuBarManager: MenuBarManager) async {
        let defaults = UserDefaults.standard
        for _ in 0..<10 {
            markPanelOpenedIfNeeded(menuBarManager)
            guard FirstLaunchPanel.shouldOpen(
                noBaseline: menuBarManager.noBaseline,
                openedBefore: defaults.bool(forKey: FirstLaunchPanel.openedKey),
                leftForSystemSettings: defaults.bool(forKey: FirstLaunchPanel.reopenKey)
            ) else { return }

            menuBarManager.showPopover()
            if menuBarManager.isPopoverShown {
                markPanelOpenedIfNeeded(menuBarManager)
                defaults.removeObject(forKey: FirstLaunchPanel.reopenKey)
                return
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private static func markPanelOpenedIfNeeded(_ menuBarManager: MenuBarManager) {
        guard FirstLaunchPanel.countsAsOpened(
            noBaseline: menuBarManager.noBaseline,
            isPanelShown: menuBarManager.isPopoverShown,
            isInReadOnlyPlace: AppLocation.isReadOnly
        ) else { return }
        UserDefaults.standard.set(true, forKey: FirstLaunchPanel.openedKey)
    }

    private func configureUpdaterIfPossible() {
        let feedURL = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String
        let publicKey = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String

        guard let feedURL, !feedURL.isEmpty, let publicKey, !publicKey.isEmpty else {
            menuBarManager.disableUpdater()
            return
        }

        let sparkleUpdateObserver = SparkleUpdateObserver(menuBarManager: menuBarManager)
        self.sparkleUpdateObserver = sparkleUpdateObserver

        let updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: sparkleUpdateObserver,
            userDriverDelegate: nil
        )
        self.updaterController = updaterController
        menuBarManager.configureUpdater(
            checkForUpdates: { [updaterController] sender in
                updaterController.checkForUpdates(sender)
            },
            checkForUpdatesInBackground: { [updaterController] in
                updaterController.updater.checkForUpdatesInBackground()
            },
            settings: MenuBarManager.UpdaterSettings(
                automaticallyChecks: { [updaterController] in
                    updaterController.updater.automaticallyChecksForUpdates
                },
                setAutomaticallyChecks: { [updaterController] enabled in
                    updaterController.updater.automaticallyChecksForUpdates = enabled
                }
            )
        )
    }
}

/// One running copy of Prunr, to decide which of two goes.
struct RunningCopy: Equatable {
    let processID: pid_t
    let launchDate: Date?

    /// The copy opened last stays. Two copies always agree on which one that is,
    /// and a copy is never older than itself.
    func isOlder(than other: RunningCopy) -> Bool {
        if let launchDate, let otherDate = other.launchDate, launchDate != otherDate {
            return launchDate < otherDate
        }
        return processID < other.processID
    }
}

enum AppLocation {
    /// The check Sparkle makes before it refuses to update.
    static let isReadOnly: Bool = {
        guard !TestHost.isActive else { return false }
        var volume = statfs()
        guard statfs(Bundle.main.bundlePath, &volume) == 0 else { return false }
        return volume.f_flags & UInt32(MNT_RDONLY) != 0
    }()
}

/// Never visible, because Prunr has no Dock icon. AppKit takes the shortcuts
/// for text fields and for closing a window from this menu.
@MainActor
enum MainMenu {
    static func make() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        // AppKit treats the first item as the app's own menu.
        let main = NSMenu()
        for submenu in [NSMenu(title: "Prunr"), edit, window] {
            let item = NSMenuItem()
            item.submenu = submenu
            main.addItem(item)
        }
        return main
    }
}

// Manual entry point — no SwiftUI App scene graph, no implicit hosting views.
@main
struct PrunrEntryPoint {
    static func main() {
        let app = NSApplication.shared
        let delegate = TestHost.isActive ? nil : AppDelegate()
        app.delegate = delegate
        // Set activation policy BEFORE starting the run loop to prevent
        // the system UpdateCycle timer from running at 60fps for a menu-bar-only app.
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
