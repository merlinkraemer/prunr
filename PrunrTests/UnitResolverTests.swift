import XCTest
@testable import Prunr

final class UnitResolverTests: XCTestCase {
    private let home = "/Users/tester"

    private func key(_ path: String) -> String {
        UnitResolver.resolve(path: path, home: home)
    }

    private func name(_ path: String) -> UnitName {
        UnitNamer.name(forKey: key(path), home: home)
    }

    // MARK: - Downloads

    func testDownloadItemIsItsOwnUnit() {
        XCTAssertEqual(key("/Users/tester/Downloads/ubuntu.iso"), "download|/Users/tester/Downloads/ubuntu.iso")
        XCTAssertEqual(name("/Users/tester/Downloads/ubuntu.iso"), UnitName(
            title: "Downloads · ubuntu.iso", shortTitle: "ubuntu.iso", category: .downloads,
            icon: .file(path: "/Users/tester/Downloads/ubuntu.iso")
        ))
    }

    func testInstallersReadAsWhatTheyInstall() {
        let path = "/Users/tester/Downloads/Xcode_26.1_Release_Candidate.xip"
        XCTAssertEqual(key(path), "download|\(path)")
        XCTAssertEqual(name(path).title, "Downloads · Xcode installer")
        XCTAssertEqual(name(path).shortTitle, "Xcode installer")
        XCTAssertEqual(name("/Users/tester/Downloads/Docker.dmg").shortTitle, "Docker installer")
        XCTAssertEqual(name("/Users/tester/Downloads/Firefox 131.0.pkg").shortTitle, "Firefox installer")
    }

    func testFilesInsideDownloadedFolderBelongToThatFolder() {
        XCTAssertEqual(
            key("/Users/tester/Downloads/Assets Pack/textures/rock.png"),
            "download|/Users/tester/Downloads/Assets Pack"
        )
        XCTAssertEqual(name("/Users/tester/Downloads/Assets Pack/textures/rock.png").title, "Downloads · Assets Pack")
    }

    func testDownloadsFolderItself() {
        XCTAssertEqual(key("/Users/tester/Downloads"), "download|/Users/tester/Downloads")
        XCTAssertEqual(name("/Users/tester/Downloads").title, "Downloads")
    }

    func testPartialDownloadKeepsRawKeyButReadsAsTheFile() {
        XCTAssertEqual(
            key("/Users/tester/Downloads/ubuntu.iso.crdownload"),
            "download|/Users/tester/Downloads/ubuntu.iso.crdownload"
        )
        XCTAssertEqual(name("/Users/tester/Downloads/ubuntu.iso.crdownload").title, "Downloads · ubuntu.iso")
        XCTAssertEqual(name("/Users/tester/Downloads/ubuntu.iso.download/data").title, "Downloads · ubuntu.iso")
    }

    func testHashNamedDownloadFallsBackToDownloads() {
        let hash = String(repeating: "a1b2c3d4", count: 4)
        XCTAssertEqual(name("/Users/tester/Downloads/\(hash).zip").title, "Downloads")
    }

    // MARK: - Trash

    func testEverythingInTrashIsOneUnit() {
        XCTAssertEqual(key("/Users/tester/.Trash/old movie.mov"), "trash|/Users/tester/.Trash")
        XCTAssertEqual(key("/Users/tester/.Trash/folder/deep/file"), "trash|/Users/tester/.Trash")
        XCTAssertEqual(name("/Users/tester/.Trash/folder/deep/file"), UnitName(title: "Trash", category: .trash))
    }

    // MARK: - Named-place fallback

    func testFallbackNamesTheFolderUnderATopLevelFolder() {
        let path = "/Users/tester/Documents/Archive/2024/taxes.pdf"
        XCTAssertEqual(key(path), "place|/Users/tester/Documents/Archive")
        XCTAssertEqual(name(path).title, "Archive · Documents")
        XCTAssertNil(name(path).context)
    }

    func testFallbackForLooseFilesAndHome() {
        XCTAssertEqual(key("/Users/tester/Documents/report.pdf"), "place|/Users/tester/Documents/report.pdf")
        XCTAssertEqual(name("/Users/tester/Documents/report.pdf").title, "report.pdf · Documents")
        XCTAssertEqual(name("/Users/tester/notes.txt").title, "notes.txt")
        XCTAssertEqual(key("/Users/tester"), "place|/Users/tester")
        XCTAssertEqual(name("/Users/tester").title, "Home folder")
    }

    func testFallbackDropsAGenericOuterFolder() {
        XCTAssertEqual(key("/Users/tester/local/3-Resources/a/b.bin"), "place|/Users/tester/local/3-Resources")
        XCTAssertEqual(name("/Users/tester/local/3-Resources/a/b.bin").title, "3-Resources")
        XCTAssertEqual(name("/Users/tester/dev/game/research/x.bin").title, "game")
        XCTAssertEqual(name("/Users/tester/Developer/game/x.bin").title, "game")
        XCTAssertEqual(name("/Users/tester/Documents/Archive/x.pdf").title, "Archive · Documents")
    }

    func testFallbackOutsideHomeUsesTwoParts() {
        XCTAssertEqual(key("/Applications/Foo.app/Contents/MacOS/Foo"), "place|/Applications/Foo.app")
        XCTAssertEqual(name("/Applications/Foo.app/Contents/MacOS/Foo").title, "Foo.app · Applications")
    }

    func testFallbackSkipsHashFolders() {
        let hash = "0123456789abcdef0123456789abcdef"
        XCTAssertEqual(name("/Users/tester/Documents/\(hash)/file").title, "Documents")
    }

    func testUnknownKindStillReadsAsAPlace() {
        XCTAssertEqual(
            UnitNamer.name(forKey: "retired-kind|/Users/tester/Documents/Archive", home: home).title,
            "Archive · Documents"
        )
    }

    // MARK: - Library/<Area>/<X>

    func testLibraryAreaItemReadsAsAppData() {
        let path = "/Users/tester/Library/Application Support/Claude/vm_bundles/x"
        XCTAssertEqual(key(path), "library|/Users/tester/Library/Application Support/Claude")
        XCTAssertEqual(name(path).title, "App data")
        XCTAssertEqual(name(path).owner, .named("Claude"))
        XCTAssertEqual(name(path).standaloneTitle, "Claude · App data")
        XCTAssertNil(name(path).context)
    }

    func testLibraryBundleIdsBecomeAppOwners() {
        let cases: [(String, UnitOwner, String)] = [
            ("Containers/com.apple.Safari/Data/x", .app(id: "com.apple.Safari"), "App data"),
            ("Group Containers/group.com.apple.notes/db", .app(id: "com.apple.notes"), "Shared data"),
            ("Group Containers/UBF8T346G9.Office/x", .named("Microsoft Office"), "Shared data"),
            ("Group Containers/group.net.whatsapp.WhatsApp.shared/Message/x", .app(id: "net.whatsapp.WhatsApp"), "Shared data"),
            ("Caches/com.example.Widget/blob", .app(id: "com.example.Widget"), "Cache"),
            ("Caches/com.google.Chrome.helper/blob", .app(id: "com.google.Chrome"), "Cache"),
            ("Caches/com.anthropic.claudefordesktop.ShipIt/x", .app(id: "com.anthropic.claudefordesktop"), "Cache"),
            ("WebKit/com.steipete.codexbar/WebsiteDataStore/x", .app(id: "com.steipete.codexbar"), "Website data"),
            ("Saved Application State/com.apple.Terminal.savedState/x", .app(id: "com.apple.Terminal"), "Saved windows"),
            ("Logs/com.acme.Tool/x.log", .app(id: "com.acme.Tool"), "Logs"),
            ("Application Support/com.apple.wallpaper/aerials/x.mov", .app(id: "com.apple.wallpaper"), "Aerial wallpapers"),
            ("Application Support/Prunr-backup-20261014-1439/prunr.db", .named("Prunr backup"), "Prunr backup")
        ]
        for (relative, owner, title) in cases {
            let unit = name("/Users/tester/Library/\(relative)")
            XCTAssertEqual(unit.owner, owner, relative)
            XCTAssertEqual(unit.title, title, relative)
        }
    }

    func testNonAppLibraryAreasBelongToTheSystem() {
        let unit = name("/Users/tester/Library/Preferences/com.apple.finder.plist")
        XCTAssertEqual(unit.title, "Preferences")
        XCTAssertEqual(unit.standaloneTitle, "Preferences")
        XCTAssertEqual(unit.owner, .system)
    }

    func testLibraryAreaAndLibraryItself() {
        XCTAssertEqual(key("/Users/tester/Library/Caches"), "library|/Users/tester/Library/Caches")
        XCTAssertEqual(name("/Users/tester/Library/Caches").title, "Caches")
        XCTAssertEqual(name("/Users/tester/Library").title, "Library files")
        let hash = "fedcba9876543210fedcba9876543210"
        XCTAssertEqual(name("/Users/tester/Library/Caches/\(hash)/x").title, "Caches")
    }

    // MARK: - Key format and stability

    func testCaseIsPreservedInTheKey() {
        XCTAssertEqual(
            key("/Users/tester/Documents/MyProject/Src/File.swift"),
            "place|/Users/tester/Documents/MyProject"
        )
        // Home matches case-insensitively, but the root keeps the incoming case.
        XCTAssertEqual(key("/users/TESTER/downloads/X.iso"), "download|/users/TESTER/downloads/X.iso")
    }

    func testPathSpellingsNormaliseToOneKey() {
        let expected = "download|/Users/tester/Downloads/a.iso"
        XCTAssertEqual(key("/Users/tester/Downloads/a.iso/"), expected)
        XCTAssertEqual(key("/Users/tester//Downloads/./a.iso"), expected)
        XCTAssertEqual(key("~/Downloads/a.iso"), expected)
    }

    func testKeyRoundTripsAndRootMayContainSeparator() {
        let parsed = UnitKey(rawValue: "place|/Users/tester/odd|name")
        XCTAssertEqual(parsed?.kind, .place)
        XCTAssertEqual(parsed?.rootPath, "/Users/tester/odd|name")
        XCTAssertEqual(parsed?.rawValue, "place|/Users/tester/odd|name")
        XCTAssertNil(UnitKey(rawValue: ""))
        XCTAssertNil(UnitKey(rawValue: "|/x"))
    }

    func testDefaultHomeIsTheUsersHome() {
        let realHome = FileManager.default.homeDirectoryForCurrentUser.path
        let path = realHome + "/Downloads/thing.dmg"
        XCTAssertEqual(UnitResolver.resolve(path: path), "download|" + path)
        XCTAssertEqual(UnitNamer.name(path: path), UnitName(
            title: "Downloads · thing installer", shortTitle: "thing installer", category: .downloads, icon: .file(path: path)
        ))
    }

    // MARK: - Guard: no hashes or bundle ids in names

    func testForbiddenTokenDetector() {
        XCTAssertTrue(UnitNamer.containsForbiddenToken("com.apple.Safari"))
        XCTAssertTrue(UnitNamer.containsForbiddenToken("x group.com.apple.notes y"))
        XCTAssertTrue(UnitNamer.containsForbiddenToken("Build 0123456789abcdef0123456789abcdef"))
        XCTAssertFalse(UnitNamer.containsForbiddenToken("Downloads · ubuntu-22.04.iso"))
        XCTAssertFalse(UnitNamer.containsForbiddenToken("Downloads · archive.tar.gz"))
        XCTAssertFalse(UnitNamer.containsForbiddenToken("Archive · Documents"))
    }

    func testNoNameContainsAHashOrDottedBundleId() {
        let hash = "0123456789abcdef0123456789ABCDEF"
        let paths = [
            "/Users/tester/Downloads/ubuntu-22.04.iso",
            "/Users/tester/Downloads/\(hash).zip",
            "/Users/tester/Downloads/com.example.tool.dmg",
            "/Users/tester/Downloads/build-\(hash)/a",
            "/Users/tester/.Trash/com.apple.Safari.plist",
            "/Users/tester/Documents/Archive/x",
            "/Users/tester/Documents/\(hash)/x",
            "/Users/tester/Documents/org.example.Thing/x",
            "/Users/tester/Library/Caches/com.spotify.client/Data/x",
            "/Users/tester/Library/Caches/com.unknown.vendor.App/x",
            "/Users/tester/Library/Caches/\(hash)/x",
            "/Users/tester/Library/Containers/com.apple.Safari/Data/x",
            "/Users/tester/Library/Containers/\(hash)/x",
            "/Users/tester/Library/Group Containers/group.com.apple.notes/x",
            "/Users/tester/Library/Group Containers/UBF8T346G9.Office/x",
            "/Users/tester/Library/Application Support/com.docker.docker/x",
            "/Users/tester/Library/Application Support/Code/User/x",
            "/Users/tester/Library/Preferences/com.apple.finder.plist",
            "/Users/tester/Library/Saved Application State/com.apple.Terminal.savedState/x",
            "/Users/tester/Library/Developer/Xcode/DerivedData/Prunr-\(hash)/Build",
            "/Users/tester/.cache/\(hash)/x",
            "/Users/tester/dev/acme/node_modules/react/index.js",
            "/Applications/com.vendor.helper.app/Contents/x",
            "/Library/Caches/com.apple.something/x",
        ]
        for path in paths {
            let unit = name(path)
            XCTAssertFalse(unit.title.isEmpty, path)
            XCTAssertFalse(UnitNamer.containsForbiddenToken(unit.title), "\(path) → \(unit.title)")
            if let detail = unit.context {
                XCTAssertFalse(UnitNamer.containsForbiddenToken(detail), "\(path) → \(detail)")
            }
            XCTAssertFalse(unit.title.contains("/"), "\(path) → \(unit.title)")
        }
    }
}
