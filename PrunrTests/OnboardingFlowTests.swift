import XCTest
@testable import Prunr

@MainActor
final class OnboardingFlowTests: PrunrTestCase {
    private let home = URL(fileURLWithPath: "/Users/sample", isDirectory: true)

    func testFolderOptionsAreHomeDesktopAndFullDisk() {
        let options = OnboardingFolderOption.options(home: home, custom: nil)

        XCTAssertEqual(options.map(\.title), ["Home", "Desktop", "Full disk"])
        XCTAssertEqual(options.map(\.subtitle), ["~", "~/Desktop", "/"])
        XCTAssertEqual(options.first?.badge, "Recommended")
        XCTAssertEqual(options.dropFirst().compactMap(\.badge), [])
        XCTAssertFalse(options.contains { $0.url.lastPathComponent == "dev" })
    }

    func testCustomFolderLeadsTheListUnlessItIsAlreadyAnOption() {
        let custom = home.appendingPathComponent("Projects", isDirectory: true)
        let withCustom = OnboardingFolderOption.options(home: home, custom: custom)
        XCTAssertEqual(withCustom.map(\.subtitle), ["~/Projects", "~", "~/Desktop", "/"])

        let desktop = home.appendingPathComponent("Desktop", isDirectory: true)
        XCTAssertEqual(OnboardingFolderOption.options(home: home, custom: desktop).count, 3)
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
