import Foundation
import GRDB

/// Errors that can occur during scanning
enum ScanError: Error, LocalizedError, Sendable {
    /// Permission denied for the given path
    case permissionDenied(String)

    /// The provided path is invalid or doesn't exist
    case invalidPath

    /// Scan was cancelled by the user
    case cancelled

    /// Scan traversal stopped making progress and was aborted
    case stalled(String)

    /// The filesystem reported an unreadable or otherwise incomplete subtree.
    case traversalFailed(String)

    /// An unknown error occurred during scanning
    case unknown(Error)

    var errorDescription: String? {
        switch self {
        case .permissionDenied(let path):
            return "Permission denied: \(path)\n\nGrant Full Disk Access in System Settings > Privacy & Security > Full Disk Access"
        case .invalidPath:
            return "Invalid path or path does not exist"
        case .cancelled:
            return "Scan cancelled"
        case .stalled(let path):
            return "Scan stalled while reading: \(path)\n\nThe scan was stopped so Prunr can recover. Try scanning a smaller folder or add this location to the ignore list."
        case .traversalFailed(let path):
            return "Scan could not read: \(path)\n\nThe previous inventory was kept so unreadable files are not mistaken for deletions."
        case .unknown(let error):
            return "Scan failed: \(error.localizedDescription)"
        }
    }

    /// Recovery suggestion for the error
    var recoverySuggestion: String? {
        switch self {
        case .permissionDenied:
            return "Go to System Settings > Privacy & Security > Full Disk Access and add Prunr to the list of allowed applications."
        case .invalidPath:
            return "Check that the path exists and you have access to it."
        case .cancelled:
            return nil
        case .stalled:
            return "Try again after excluding problematic folders, or choose a more specific tracked path."
        case .traversalFailed:
            return "Check access to this folder, then try again."
        case .unknown:
            return "Try again or contact support if the problem persists."
        }
    }
}

/// Recognises failures that come from a full disk, whichever layer reports them.
enum DiskFull {
    /// With less than this left, SQLite's vague "disk I/O error" and "cannot
    /// open" mean that there is no room, not that the drive is broken.
    static let nearlyNoSpaceBytes: Int64 = 50_000_000

    static func isCause(of error: any Error, freeBytes: Int64?) -> Bool {
        if case ScanError.unknown(let underlying) = error {
            return isCause(of: underlying, freeBytes: freeBytes)
        }
        if let databaseError = error as? GRDB.DatabaseError {
            if databaseError.resultCode == .SQLITE_FULL { return true }
            let isVague = databaseError.resultCode == .SQLITE_IOERR || databaseError.resultCode == .SQLITE_CANTOPEN
            guard isVague, let freeBytes else { return false }
            return freeBytes < nearlyNoSpaceBytes
        }
        let nsError = error as NSError
        return (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError)
            || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC))
    }

    /// Space that is really free now, without what macOS could still purge.
    static func freeBytes(at url: URL = FileManager.default.homeDirectoryForCurrentUser) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return values?.volumeAvailableCapacity.map { Int64($0) }
    }
}

extension ScanError {
    /// What the panel says when a scan the user started did not finish.
    static func panelText(for error: any Error, freeBytes: Int64?) -> String {
        if DiskFull.isCause(of: error, freeBytes: freeBytes) {
            return "The scan did not finish. Your disk is too full. Free up some space and try again."
        }
        switch error as? ScanError {
        case .permissionDenied(let path):
            return "The scan did not finish. Prunr is not allowed to read \(ScanFolderName(path: path).phrase). Allow it in System Settings and try again."
        case .invalidPath:
            return "The scan did not finish. The folder could not be found."
        case .stalled:
            return "The scan got stuck and stopped. If macOS asked you a question, answer it and try again."
        case .traversalFailed(let path):
            return "The scan did not finish. Prunr could not read \(ScanFolderName(path: path).title). Try again."
        case .cancelled, .unknown, nil:
            return "The scan did not finish. Something went wrong. Try again."
        }
    }
}
