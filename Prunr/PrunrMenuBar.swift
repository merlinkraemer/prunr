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
        configureUpdaterIfPossible()

        menuBarManager.setDatabaseOpening(true)
        Task { @MainActor [menuBarManager] in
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

    /// Right after launch the menu bar item may not be on screen yet, so the
    /// panel gets a few tries. Without success the next launch tries again.
    private static func openPanelOnFirstLaunch(_ menuBarManager: MenuBarManager) async {
        let defaults = UserDefaults.standard
        for _ in 0..<10 {
            guard FirstLaunchPanel.shouldOpen(
                noBaseline: menuBarManager.noBaseline,
                openedBefore: defaults.bool(forKey: FirstLaunchPanel.openedKey)
            ) else { return }

            menuBarManager.showPopover()
            if menuBarManager.isPopoverShown {
                defaults.set(true, forKey: FirstLaunchPanel.openedKey)
                return
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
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
