import Foundation

enum OnboardingPage: Int, CaseIterable {
    case folder
    case permissions
    case scan

    var number: Int {
        rawValue + 1
    }

    var title: String {
        switch self {
        case .folder:
            return "Folder"
        case .permissions:
            return "Access"
        case .scan:
            return "Scan"
        }
    }

    static func maxUnlocked(folderChosen: Bool, accessGranted: Bool, accessSkipped: Bool) -> OnboardingPage {
        guard folderChosen else { return .folder }
        guard accessGranted || accessSkipped else { return .permissions }
        return .scan
    }

    /// Before the first choice Continue takes the highlighted folder. After that
    /// it needs the chosen folder to be there.
    static func canContinue(folderChosen: Bool, folderExists: Bool) -> Bool {
        !folderChosen || folderExists
    }

    static func canStartScan(accessGranted: Bool, accessSkipped: Bool) -> Bool {
        accessGranted || accessSkipped
    }
}

/// Prunr has no window and no Dock icon, so the panel opens by itself for
/// someone who has not scanned yet: once on the first launch, and once more
/// after the restart macOS asks for when Full Disk Access is switched on.
enum FirstLaunchPanel {
    static let openedKey = "didOpenPanelOnFirstLaunch"
    /// Set when setup sends the user to System Settings.
    static let reopenKey = "reopenSetupAfterAccessChange"

    static func shouldOpen(noBaseline: Bool, openedBefore: Bool, leftForSystemSettings: Bool) -> Bool {
        noBaseline && (!openedBefore || leftForSystemSettings)
    }

    /// Whether the panel needs no more opening by itself. The mark is kept per
    /// app, not per copy, so a start from the disk image does not count: the
    /// copy in Applications comes next. Whoever has a scan already knows Prunr.
    static func countsAsOpened(noBaseline: Bool, isPanelShown: Bool, isInReadOnlyPlace: Bool) -> Bool {
        !noBaseline || (isPanelShown && !isInReadOnlyPlace)
    }
}

/// White on the accent colour is unreadable when the accent is yellow.
enum AccentLabel {
    static func usesDarkText(red: Double, green: Double, blue: Double) -> Bool {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        let whiteContrast = 1.05 / (luminance + 0.05)
        return whiteContrast < 2
    }
}

struct OnboardingFolderOption: Identifiable, Equatable {
    let id: String
    let title: String
    let badge: String?
    let subtitle: String
    let url: URL

    /// The folder setup highlights: once one was chosen, the one that gets
    /// scanned, also when Settings changed it since. Nil before the first choice.
    static func chosenFolder(storedPath: String?, scanFolderPath: String) -> URL? {
        storedPath == nil ? nil : URL(fileURLWithPath: scanFolderPath, isDirectory: true)
    }

    static func options(home: URL, custom: URL?) -> [OnboardingFolderOption] {
        let desktop = home.appendingPathComponent("Desktop", isDirectory: true)
        var options = [
            OnboardingFolderOption(
                id: "home",
                title: "Home",
                badge: "Recommended",
                subtitle: displayPath(for: home, home: home),
                url: home
            ),
            OnboardingFolderOption(
                id: "desktop",
                title: "Desktop",
                badge: nil,
                subtitle: displayPath(for: desktop, home: home),
                url: desktop
            )
        ]

        if let custom, !options.contains(where: { $0.url.standardizedFileURL == custom.standardizedFileURL }) {
            options.insert(
                OnboardingFolderOption(
                    id: "custom",
                    title: custom.standardizedFileURL.path == "/" ? "Whole disk" : "Custom folder",
                    badge: nil,
                    subtitle: displayPath(for: custom, home: home),
                    url: custom
                ),
                at: 0
            )
        }

        return options
    }

    static func displayPath(for url: URL, home: URL) -> String {
        let path = url.standardizedFileURL.path
        let homePath = home.standardizedFileURL.path

        if path == "/" {
            return "/"
        }
        if path == homePath {
            return "~"
        }
        if path.hasPrefix(homePath + "/") {
            return "~" + path.dropFirst(homePath.count)
        }
        return path
    }
}
