import Foundation

/// A folder picked in setup or Settings. In Settings nothing switches until the
/// user applies it.
enum FolderChange {
    /// The real place behind a link. A scan does not enter a linked folder, and
    /// macOS reports changes under the real path.
    static func resolved(_ url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Why the picked folder cannot be watched, or nil. The folder Prunr already
    /// watches stays accepted.
    static func refusal(picked: URL, currentPath: String) -> String? {
        let path = resolved(picked).path
        guard path != URL(fileURLWithPath: currentPath, isDirectory: true).standardizedFileURL.path else { return nil }

        if path == "/" || path == "/System/Volumes/Data" {
            return "Prunr can't watch the whole disk. Choose Home or another folder."
        }
        // Any folder inside would be skipped because of where it is.
        if ScanSkipRules.shouldSkipDirectory(path: path + "/folder", ignoredNames: []) {
            return "Prunr can't measure this folder. iCloud Drive and Mail are left out. Choose another folder."
        }
        return nil
    }

    /// The picked folder, or nil when it is the one Prunr already watches.
    static func pending(picked: URL, currentPath: String) -> URL? {
        let pickedURL = resolved(picked)
        let currentURL = URL(fileURLWithPath: currentPath, isDirectory: true).standardizedFileURL
        return pickedURL.path == currentURL.path ? nil : pickedURL
    }
}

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

    var displayPath: String {
        guard path.hasPrefix(homePath + "/") else { return path }
        return "~" + path.dropFirst(homePath.count)
    }
}
