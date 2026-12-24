import Foundation
import Sparkle

@MainActor
final class SparkleUpdateObserver: NSObject, SPUUpdaterDelegate {
    private weak var menuBarManager: MenuBarManager?

    init(menuBarManager: MenuBarManager) {
        self.menuBarManager = menuBarManager
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        menuBarManager?.notifyUpdateAvailable(
            shortVersion: item.displayVersionString,
            buildVersion: item.versionString
        )
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        menuBarManager?.notifyUpdateNotAvailable()
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        menuBarManager?.notifyUpdateNotAvailable()
    }

    func updater(
        _ updater: SPUUpdater,
        userDidMake choice: SPUUserUpdateChoice,
        forUpdate updateItem: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        guard choice == .skip else { return }
        menuBarManager?.notifyUpdateSkipped(version: updateItem.displayVersionString)
    }

    /// Called after every check, also one that never reached the update server.
    func updater(
        _ updater: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: (any Error)?
    ) {
        guard let error, UpdateCheckRecord.isFailedCheck(error as NSError) else { return }
        menuBarManager?.notifyUpdateCheckFailed()
    }
}
