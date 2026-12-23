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

    var displayPath: String {
        guard path.hasPrefix(homePath + "/") else { return path }
        return "~" + path.dropFirst(homePath.count)
    }
}
