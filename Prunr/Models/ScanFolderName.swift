import Foundation

struct ScanFolderName: Equatable {
    let path: String
    private let homePath: String

    init(path: String, homePath: String = NSHomeDirectory()) {
        self.path = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
        self.homePath = URL(fileURLWithPath: homePath, isDirectory: true).standardizedFileURL.path
    }

    var isHome: Bool { path == homePath }

    var isWholeDisk: Bool { path == "/" }

    var title: String {
        if isHome { return "Home" }
        if isWholeDisk { return "Whole disk" }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    var phrase: String {
        if isHome { return "your home folder" }
        if isWholeDisk { return "your whole disk" }
        return "the \(title) folder"
    }

    /// What the scan leaves out (`ScanSkipRules`) and what lies outside the
    /// folder, for Settings.
    var unmeasuredPlaces: String {
        if isHome { return "Photos, iCloud Drive, Mail, apps, the system and other users." }
        if isWholeDisk { return "Photos, iCloud Drive, Mail and what macOS keeps private." }
        return "Photos, iCloud Drive, Mail and everything outside \(phrase)."
    }

    /// What Full Disk Access opens in this folder.
    private var protectedPlaces: String {
        isHome || isWholeDisk ? "the Trash, Messages and Safari data" : "folders macOS protects"
    }

    /// Why setup asks for Full Disk Access.
    var accessReason: String { "So Prunr can see \(protectedPlaces)." }

    /// The Full Disk Access line in Settings. `isFolderBlocked`: macOS refuses
    /// even the folder itself.
    func accessDetail(isGranted: Bool, isFolderBlocked: Bool) -> String {
        if isGranted { return "Lets Prunr see \(protectedPlaces) in \(phrase)." }
        if isFolderBlocked { return "Prunr cannot read \(phrase)." }
        return "Needed to see \(protectedPlaces) in \(phrase)."
    }

    var displayPath: String {
        guard path.hasPrefix(homePath + "/") else { return path }
        return "~" + path.dropFirst(homePath.count)
    }
}
