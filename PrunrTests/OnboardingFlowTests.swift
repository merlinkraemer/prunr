import XCTest
@testable import Prunr

@MainActor
final class OnboardingFlowTests: PrunrTestCase {
    private let home = URL(fileURLWithPath: "/Users/sample", isDirectory: true)

    func testFolderOptionsAreHomeAndDesktop() {
        let options = OnboardingFolderOption.options(home: home, custom: nil)

        XCTAssertEqual(options.map(\.title), ["Home", "Desktop"])
        XCTAssertEqual(options.map(\.subtitle), ["~", "~/Desktop"])
        XCTAssertEqual(options.first?.badge, "Recommended")
        XCTAssertEqual(options.dropFirst().compactMap(\.badge), [])
        XCTAssertFalse(options.contains { $0.url.lastPathComponent == "dev" })
    }

    func testCustomFolderLeadsTheListUnlessItIsAlreadyAnOption() {
        let custom = home.appendingPathComponent("Projects", isDirectory: true)
        let withCustom = OnboardingFolderOption.options(home: home, custom: custom)
        XCTAssertEqual(withCustom.map(\.subtitle), ["~/Projects", "~", "~/Desktop"])

        let desktop = home.appendingPathComponent("Desktop", isDirectory: true)
        XCTAssertEqual(OnboardingFolderOption.options(home: home, custom: desktop).count, 2)
    }

    func testSomeoneWatchingTheWholeDiskKeepsItInSetup() {
        let options = OnboardingFolderOption.options(home: home, custom: URL(fileURLWithPath: "/"))
        XCTAssertEqual(options.map(\.title), ["Whole disk", "Home", "Desktop"])
        XCTAssertNil(FolderChange.refusal(picked: URL(fileURLWithPath: "/"), currentPath: "/"))
    }

    func testFoldersPrunrCannotWatchAreRefused() {
        func refusal(_ path: String) -> String? {
            FolderChange.refusal(picked: URL(fileURLWithPath: path, isDirectory: true), currentPath: "/Users/sample")
        }

        XCTAssertEqual(refusal("/"), "Prunr can't watch the whole disk. Choose Home or another folder.")
        XCTAssertNotNil(refusal("/System/Volumes/Data"))
        for path in [
            "/Users/sample/Library/Mobile Documents/com~apple~CloudDocs",
            "/Users/sample/Library/Mobile Documents/com~apple~CloudDocs/Work",
            "/Users/sample/Library/Mail"
        ] {
            XCTAssertEqual(
                refusal(path),
                "Prunr can't measure this folder. iCloud Drive and Mail are left out. Choose another folder.",
                path
            )
        }
        for path in ["/Users/sample", "/Users/sample/Documents", "/Users/sample/Library", "/Volumes/Backup"] {
            XCTAssertNil(refusal(path), path)
        }
    }

    func testALinkedFolderIsWatchedAtItsRealPlace() throws {
        let root = FolderChange.resolved(try createTrackedPathDirectory(named: "PrunrLink"))
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("Real", isDirectory: true)
        let link = root.appendingPathComponent("Desktop", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let settings = SettingsStore.shared
        let before = settings.mainBasePath
        defer {
            settings.setMainBasePath(URL(fileURLWithPath: before, isDirectory: true))
            settings.clearPendingScopeChanges()
        }
        settings.setMainBasePath(link)
        XCTAssertEqual(settings.mainBasePath, real.path)

        XCTAssertNil(FolderChange.pending(picked: link, currentPath: real.path))
        XCTAssertEqual(
            FolderChange.pending(picked: link, currentPath: link.path)?.path, real.path,
            "Picking a linked folder again repairs an old choice"
        )
    }

    func testContinueNeedsAChosenFolderToBeThere() {
        XCTAssertTrue(OnboardingPage.canContinue(folderChosen: false, folderExists: false))
        XCTAssertTrue(OnboardingPage.canContinue(folderChosen: true, folderExists: true))
        XCTAssertFalse(OnboardingPage.canContinue(folderChosen: true, folderExists: false))
    }

    func testDisplayPathShortensOnlyTheHomeFolder() {
        XCTAssertEqual(OnboardingFolderOption.displayPath(for: home, home: home), "~")
        XCTAssertEqual(OnboardingFolderOption.displayPath(for: URL(fileURLWithPath: "/"), home: home), "/")
        XCTAssertEqual(
            OnboardingFolderOption.displayPath(for: URL(fileURLWithPath: "/Users/sample2/x"), home: home),
            "/Users/sample2/x"
        )
    }

    func testNotNowUnlocksTheScanStepWithoutAccess() {
        XCTAssertEqual(OnboardingPage.maxUnlocked(folderChosen: false, accessGranted: true, accessSkipped: true), .folder)
        XCTAssertEqual(OnboardingPage.maxUnlocked(folderChosen: true, accessGranted: false, accessSkipped: false), .permissions)
        XCTAssertEqual(OnboardingPage.maxUnlocked(folderChosen: true, accessGranted: false, accessSkipped: true), .scan)
        XCTAssertEqual(OnboardingPage.maxUnlocked(folderChosen: true, accessGranted: true, accessSkipped: false), .scan)
    }

    func testStartScanIsEnabledAfterNotNow() {
        XCTAssertFalse(OnboardingPage.canStartScan(accessGranted: false, accessSkipped: false))
        XCTAssertTrue(OnboardingPage.canStartScan(accessGranted: false, accessSkipped: true))
        XCTAssertTrue(OnboardingPage.canStartScan(accessGranted: true, accessSkipped: false))
    }

    func testPanelOpensByItselfOnlyOnceAndOnlyBeforeTheFirstScan() {
        func opens(noBaseline: Bool, openedBefore: Bool, leftForSystemSettings: Bool = false) -> Bool {
            FirstLaunchPanel.shouldOpen(
                noBaseline: noBaseline, openedBefore: openedBefore, leftForSystemSettings: leftForSystemSettings
            )
        }

        XCTAssertTrue(opens(noBaseline: true, openedBefore: false))
        XCTAssertFalse(opens(noBaseline: true, openedBefore: true))
        XCTAssertFalse(opens(noBaseline: false, openedBefore: false))
        XCTAssertFalse(opens(noBaseline: false, openedBefore: true))

        // Switching on Full Disk Access restarts Prunr in the middle of setup.
        XCTAssertTrue(opens(noBaseline: true, openedBefore: true, leftForSystemSettings: true))
        XCTAssertFalse(opens(noBaseline: false, openedBefore: true, leftForSystemSettings: true))
    }

    func testAStartFromTheDiskImageDoesNotCountAsOpenedButAScanDoes() {
        func counts(noBaseline: Bool, shown: Bool, readOnly: Bool = false) -> Bool {
            FirstLaunchPanel.countsAsOpened(noBaseline: noBaseline, isPanelShown: shown, isInReadOnlyPlace: readOnly)
        }

        XCTAssertTrue(counts(noBaseline: true, shown: true))
        XCTAssertFalse(counts(noBaseline: true, shown: true, readOnly: true))
        XCTAssertFalse(counts(noBaseline: true, shown: false))
        XCTAssertTrue(counts(noBaseline: false, shown: false), "A later folder change must not open the panel at login")
    }

    func testOnlyTheOlderOfTwoCopiesQuits() {
        let early = Date(timeIntervalSince1970: 1_000)
        let late = Date(timeIntervalSince1970: 2_000)
        func copy(_ processID: pid_t, _ launchDate: Date?) -> RunningCopy {
            RunningCopy(processID: processID, launchDate: launchDate)
        }

        XCTAssertTrue(copy(900, early).isOlder(than: copy(100, late)), "The date counts before the process number")
        let pairs = [
            (copy(900, early), copy(100, late)), (copy(1, early), copy(2, early)),
            (copy(1, nil), copy(2, late)), (copy(1, nil), copy(2, nil))
        ]
        for (first, second) in pairs {
            XCTAssertNotEqual(first.isOlder(than: second), second.isOlder(than: first), "Exactly one copy stays")
            XCTAssertFalse(first.isOlder(than: first), "Never itself")
        }
    }

    func testSetupHighlightsTheFolderThatWillBeScanned() {
        XCTAssertNil(OnboardingFolderOption.chosenFolder(storedPath: nil, scanFolderPath: "/Users/sample"))
        XCTAssertEqual(
            OnboardingFolderOption.chosenFolder(storedPath: "/Users/sample", scanFolderPath: "/Users/sample/Documents")?.path,
            "/Users/sample/Documents"
        )
    }

    func testFullDiskAccessIsNeededOnlyWhereProtectedFoldersAre() {
        func needed(_ path: String) -> Bool {
            PermissionsService.coversProtectedLocations([URL(fileURLWithPath: path, isDirectory: true)], home: home)
        }

        XCTAssertTrue(needed("/"))
        XCTAssertTrue(needed("/Users/sample"))
        XCTAssertTrue(needed("/Users/sample/Library"))
        XCTAssertFalse(needed("/Users/sample/Desktop"))
        XCTAssertFalse(needed("/Users/sample/Library/Caches"))
        XCTAssertFalse(needed("/Users/sample2"))
    }

    func testReadableFolderWithoutProtectedFoldersReportsAccessNotNeeded() throws {
        let folder = try createTrackedPathDirectory(named: "PrunrAccess")
        defer { try? FileManager.default.removeItem(at: folder) }

        let report = PermissionsService.shared.evaluateScanScopeAccess(scanRootURLs: [folder])
        XCTAssertTrue(report.isGranted)
        XCTAssertFalse(report.needsFullDiskAccess)
    }

    func testOnlyAYellowAccentGetsADarkButtonLabel() {
        XCTAssertTrue(AccentLabel.usesDarkText(red: 1, green: 0.776, blue: 0))
        XCTAssertFalse(AccentLabel.usesDarkText(red: 0, green: 0.478, blue: 1))
        XCTAssertFalse(AccentLabel.usesDarkText(red: 0.969, green: 0.510, blue: 0.106))
        XCTAssertFalse(AccentLabel.usesDarkText(red: 0.384, green: 0.729, blue: 0.275))
        XCTAssertFalse(AccentLabel.usesDarkText(red: 0.55, green: 0.55, blue: 0.55))
    }

    func testFoldersMacOSAsksAboutAreLimitedToTheScanFolder() {
        func names(inside path: String) -> [String] {
            PermissionsService.foldersMacOSAsksAbout(inside: URL(fileURLWithPath: path, isDirectory: true), home: home)
                .map(\.lastPathComponent)
        }

        XCTAssertEqual(names(inside: "/Users/sample"), ["Desktop", "Documents", "Downloads"])
        XCTAssertEqual(names(inside: "/"), ["Desktop", "Documents", "Downloads"])
        XCTAssertEqual(names(inside: "/Users/sample/Desktop"), ["Desktop"])
        XCTAssertEqual(names(inside: "/Users/sample/Projects"), [])
        XCTAssertEqual(names(inside: "/Users/sample2"), [])
    }

        func testStepPillsReadFolderAccessScan() {
        XCTAssertEqual(OnboardingPage.allCases.map(\.title), ["Folder", "Access", "Scan"])
    }
}
