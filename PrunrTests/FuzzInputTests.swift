import XCTest
import Darwin
@testable import Prunr

/// Fuzz-style checks for the pure parsers and formatters that take odd input
/// (file names, paths, bundle ids, dates, byte counts). Seeded and bounded:
/// the same inputs on every run, well under 20 s in total.
final class FuzzInputTests: XCTestCase {
    // MARK: - Deterministic input

    private struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static let seed: UInt64 = 20_261_209
    private let home = "/Users/alex"

    private static let components: [String] = [
        "", ".", "..", "~", " ", "Library", "Caches", "Application Support", "Developer", "node_modules",
        ".Trash", "Downloads", "Steam", "steamapps", "com.apple.Safari", "group.com.apple.notes",
        "UBF8T346G9.Office", "iCloud~com~culturedcode~ThingsMac", "Prunr-backup-20261014-1439",
        "0123456789abcdef0123456789abcdef0123456789abcdef", "00000000-0000-4000-8000-000000000000",
        "Gr\u{00FC}\u{00DF}e", "e\u{0301}", "\u{1F600}\u{1F4BE}", "\u{202E}gnp.exe", "a\u{0000}b", "tab\there", "new\nline",
        String(repeating: "a", count: 255), String(repeating: "\u{00E9}", count: 300), String(repeating: ".a", count: 400),
        "com." + String(repeating: "a.", count: 500) + "b", "com.apple.Safari.helper.helper.helper",
        String(decoding: [0xFF, 0xFE, 0x41, 0xC0, 0xAF, 0x80], as: UTF8.self),
        "__proto__", "%00", "../..", "Mobile Documents", "Xcode.photoslibrary", ".DS_Store", "x.swp",
    ]

    private func randomPath(_ rng: inout SplitMix64) -> String {
        var parts: [String] = []
        for _ in 0..<Int.random(in: 0...14, using: &rng) {
            parts.append(Self.components.randomElement(using: &rng)!)
        }
        let prefix = ["/", "", "~/", "/Users/alex/", "/Users/alex/Library/", "//", "/Volumes/X/"].randomElement(using: &rng)!
        return prefix + parts.joined(separator: "/")
    }

    // MARK: - Bytes

    func testFormattedBytesEdges() {
        let values: [Int64] = [
            0, 1, -1, 999, 1_000, 1_001, 999_499, 999_500, 999_999, 1_000_000, 999_999_999, 1_000_000_000,
            999_950_000_000_000, 1_000_000_000_000_000, Int64.max, Int64.min, Int64.min + 1, Int64.max - 1,
        ]
        for value in values {
            let text = formattedBytes(value)
            XCTAssertFalse(text.isEmpty, "\(value)")
            XCTAssertFalse(text.contains("nan") || text.contains("inf"), "\(value) -> \(text)")
        }
        XCTAssertEqual(formattedBytes(0), "0 B")
        XCTAssertEqual(formattedBytes(-1), "-1 B")
        XCTAssertEqual(formattedBytes(1_000), "1 KB")
        XCTAssertTrue(formattedBytes(Int64.max).hasSuffix(" TB"))
        XCTAssertTrue(formattedBytes(Int64.min).hasPrefix("-"))
        var rng = SplitMix64(state: Self.seed)
        for _ in 0..<2_000 {
            let value = Int64(bitPattern: rng.next()) >> Int.random(in: 0...62, using: &rng)
            XCTAssertFalse(formattedBytes(value).isEmpty)
        }
    }

    // MARK: - Dates and the footer / feed sentences

    func testDateSentencesSurviveExtremeDates() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let dates: [Date] = [
            now, .distantPast, .distantFuture, Date(timeIntervalSince1970: 0), Date(timeIntervalSince1970: -1),
            Date(timeIntervalSinceReferenceDate: 1e12), Date(timeIntervalSinceReferenceDate: -1e12),
            now.addingTimeInterval(1), now.addingTimeInterval(-59), now.addingTimeInterval(-3_600),
            now.addingTimeInterval(-86_400 * 365 * 100),
        ]
        for date in dates {
            XCTAssertFalse(EpisodeBuilder.dayLabel(for: date, calendar: calendar).isEmpty)
            XCTAssertFalse(EpisodeBuilder.quietLabel(since: date, calendar: calendar).isEmpty)
            XCTAssertFalse(EpisodeBuilder.watchingSinceLabel(date, calendar: calendar).isEmpty)
            XCTAssertFalse(FooterStatus.watchingSinceText(date, calendar: calendar).isEmpty)
            XCTAssertTrue(FooterStatus.updatedText(since: date, now: now, calendar: calendar).hasPrefix("Updated"))
            XCTAssertTrue(FooterStatus.updatedText(since: now, now: date, calendar: calendar).hasPrefix("Updated"))
        }
        XCTAssertEqual(FooterStatus.updatedText(since: now.addingTimeInterval(1_000), now: now, calendar: calendar), "Updated just now")
        XCTAssertEqual(FooterStatus.updatedText(since: now.addingTimeInterval(-120), now: now, calendar: calendar), "Updated 2 min ago")
    }

    /// A corrupt or absurd stored timestamp must not trap the footer.
    func testUpdatedTextSurvivesAbsurdTimestamps() {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for seconds in [1e18, 1e100, 1e300, Double.greatestFiniteMagnitude] {
            let text = FooterStatus.updatedText(since: Date(timeIntervalSinceReferenceDate: -seconds), now: now, calendar: calendar)
            XCTAssertTrue(text.hasPrefix("Updated"), "\(seconds)")
        }
        let nanText = FooterStatus.updatedText(since: Date(timeIntervalSinceReferenceDate: .nan), now: now, calendar: calendar)
        XCTAssertTrue(nanText.hasPrefix("Updated"))
        let infText = FooterStatus.updatedText(since: Date(timeIntervalSinceReferenceDate: -.infinity), now: now, calendar: calendar)
        XCTAssertTrue(infText.hasPrefix("Updated"))
    }

    // MARK: - Paths and names

    func testTildePathEdges() {
        XCTAssertEqual(EpisodeBuilder.tildePath("/Users/alex", home: home), "~")
        XCTAssertEqual(EpisodeBuilder.tildePath("/Users/alex/Library", home: home), "~/Library")
        XCTAssertEqual(EpisodeBuilder.tildePath("/Users/alexander/Library", home: home), "/Users/alexander/Library")
        XCTAssertEqual(EpisodeBuilder.tildePath("", home: home), "")
        var rng = SplitMix64(state: Self.seed &+ 1)
        for _ in 0..<500 {
            _ = EpisodeBuilder.tildePath(randomPath(&rng), home: randomPath(&rng))
        }
    }

    func testResolverAndNamerSurviveRandomPaths() {
        var rng = SplitMix64(state: Self.seed &+ 2)
        for _ in 0..<1_500 {
            let path = randomPath(&rng)
            let key = UnitResolver.resolveKey(path: path, home: home)
            XCTAssertFalse(key.kind.rawValue.isEmpty, path)
            // The persisted key parses back to the same kind and root.
            let parsed = UnitKey(rawValue: key.rawValue)
            XCTAssertEqual(parsed, key, path)
            let name = UnitNamer.name(for: key, home: home)
            XCTAssertFalse(name.title.isEmpty, path)
        }
    }

    func testNamerHandlesHomeVariants() {
        for testHome in ["", "/", "/Users/alex", "/Users/alex/", "//Users//alex", "/Users/\u{00E9}", "relative/home"] {
            for path in ["/", "", "~", "~/", "/Users/alex/Library/Caches/com.spotify.client", "/Users/alex"] {
                let name = UnitNamer.name(path: path, home: testHome)
                XCTAssertFalse(name.title.isEmpty, "\(testHome) | \(path)")
            }
        }
    }

    func testUnitKeyParsing() {
        XCTAssertNil(UnitKey(rawValue: ""))
        XCTAssertNil(UnitKey(rawValue: "|"))
        XCTAssertNil(UnitKey(rawValue: "|/x"))
        XCTAssertNil(UnitKey(rawValue: "no separator"))
        XCTAssertEqual(UnitKey(rawValue: "place|")?.rootPath, "")
        XCTAssertEqual(UnitKey(rawValue: "place|/a|b")?.rootPath, "/a|b")
        var rng = SplitMix64(state: Self.seed &+ 3)
        for _ in 0..<500 {
            let raw = (0..<Int.random(in: 0...6, using: &rng)).map { _ in
                ["|", "place", "app", "/", "\u{0000}", "\u{1F600}", "..", ""].randomElement(using: &rng)!
            }.joined()
            let name = UnitNamer.name(forKey: raw, home: home)
            XCTAssertFalse(name.title.isEmpty, raw)
            if let key = UnitKey(rawValue: raw) { XCTAssertEqual(key.rawValue, raw) }
        }
    }

    func testSanitizeStripsMachineTokensFromCuratedNames() {
        let cases = [
            "0123456789abcdef0123456789abcdef0123456789abcdef",
            "Backup-00000000-0000-4000-8000-000000000000",
            "com.apple.Safari",
            "group.com.apple.notes cache",
        ]
        for text in cases {
            XCTAssertFalse(UnitNamer.containsForbiddenToken(UnitNamer.sanitize(text)), text)
        }
        XCTAssertEqual(UnitNamer.sanitize(""), "")
        XCTAssertEqual(UnitNamer.sanitize(" · - "), "")
    }

    func testNameHelpersSurviveRandomComponents() {
        var rng = SplitMix64(state: Self.seed &+ 4)
        let started = Date()
        for component in Self.components {
            _ = UnitNamer.displayComponent(component)
            _ = UnitNamer.appDisplayName(component)
            _ = UnitNamer.plainStem(component)
            _ = UnitNamer.sanitize(component)
            _ = AppIdentity.canonical(component)
            _ = AppIdentity.bareName(component)
            _ = AppIdentity.icloudIdentifier(component)
            _ = AppIdentity.fallbackName(forIdentifier: component)
            _ = CacheApplicationIconResolver.bundleIdentifierCandidates(for: component)
            _ = GrowthCategory.cacheApplicationDisplayName(for: component)
            _ = GrowthCategory.categorize(path: component, home: home)
        }
        for _ in 0..<1_000 {
            let text = (0..<Int.random(in: 0...8, using: &rng)).map { _ in
                Self.components.randomElement(using: &rng)!
            }.joined(separator: [".", "-", "_", " ", "~", ""].randomElement(using: &rng)!)
            _ = UnitNamer.sanitize(text)
            _ = UnitNamer.plainStem(text)
            _ = UnitNamer.appDisplayName(text)
            _ = AppIdentity.canonical(text)
            _ = AppIdentity.icloudIdentifier(text)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 20, "name helpers took too long (regex backtracking?)")
    }

    func testLongHostileNamesDoNotBacktrack() {
        let started = Date()
        let hostile = [
            String(repeating: "a.", count: 20_000),
            "com." + String(repeating: "a-", count: 20_000),
            String(repeating: "0", count: 100_000),
            String(repeating: "0123456789abcdef-", count: 5_000),
            String(repeating: "\u{1F600}", count: 20_000),
            String(repeating: "com.a.", count: 10_000),
        ]
        for text in hostile {
            _ = UnitNamer.sanitize(text)
            _ = UnitNamer.containsForbiddenToken(text)
            _ = UnitNamer.plainStem(text)
            _ = AppIdentity.canonical(text)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
    }

    func testNoiseFilterAndSkipRulesSurviveRandomPaths() {
        var rng = SplitMix64(state: Self.seed &+ 5)
        for _ in 0..<1_500 {
            let path = randomPath(&rng)
            _ = FSEventsNoiseFilter.shouldIgnore(path)
            _ = ScanSkipRules.shouldSkipDirectory(path: path, ignoredNames: ["node_modules", ""])
            _ = ScanSkipRules.shouldSkip(path: path, isDirectory: Bool.random(using: &rng), belowRoot: "/Users/alex", ignoredNames: [])
            _ = ScanSkipRules.shouldSkip(path: path, isDirectory: true, belowRoot: "/", ignoredNames: [])
        }
        XCTAssertTrue(FSEventsNoiseFilter.shouldIgnore("/Users/alex/Documents/.DS_Store"))
        XCTAssertFalse(FSEventsNoiseFilter.shouldIgnore("/Users/alex/Documents/report.pdf"))
    }

    func testScanFolderNameSurvivesOddPaths() {
        for path in ["", "/", "//", "~", "../..", "/a/../../b", "/Users/alex/\u{1F600}", String(repeating: "a/", count: 500), "a\u{0000}b"] {
            let folder = ScanFolderName(path: path, homePath: "/Users/alex")
            XCTAssertFalse(folder.phrase.isEmpty, path)
            _ = folder.title
            _ = folder.displayPath
        }
        XCTAssertEqual(ScanFolderName(path: "/Users/alex", homePath: "/Users/alex").title, "Home")
        XCTAssertEqual(ScanFolderName(path: "/", homePath: "/Users/alex").phrase, "your whole disk")
    }

    // MARK: - App catalog

    func testAppCatalogSurvivesHostileEntriesAndOwners() {
        var rng = SplitMix64(state: Self.seed &+ 6)
        var entries: [AppCatalogEntry] = []
        for index in 0..<200 {
            let id = Self.components.randomElement(using: &rng)!
            let name = Self.components.randomElement(using: &rng)!
            entries.append(AppCatalogEntry(bundleIdentifier: id, name: name, names: [name, id], path: "/Applications/\(index).app"))
        }
        entries.append(AppCatalogEntry(bundleIdentifier: "", name: "", names: [""], path: ""))
        let catalog = AppCatalog(entries: entries)
        for _ in 0..<1_000 {
            let text = Self.components.randomElement(using: &rng)!
            let vendor = Bool.random(using: &rng) ? Self.components.randomElement(using: &rng)! : nil
            _ = catalog.entry(forIdentifier: text)
            _ = catalog.entry(named: text, vendor: vendor)
            _ = catalog.resolve(.app(id: text))
            _ = catalog.resolve(.named(text, vendor: vendor))
        }
        XCTAssertEqual(AppCatalog.empty.resolve(.named("Chrome", vendor: "Google")).displayName, "Chrome")
    }

    // MARK: - Real directory entries

    private func makeTree() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrunrFuzz-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Creates a file whose name is raw bytes. APFS refuses ill-formed UTF-8,
    /// so a failure here is expected and not an error.
    @discardableResult
    private func createFile(in directory: URL, nameBytes: [UInt8], size: Int) -> Bool {
        var path = Array(directory.path.utf8) + [0x2F] + nameBytes + [0]
        let descriptor = path.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buffer.count) {
                open($0, O_CREAT | O_WRONLY, 0o644)
            }
        }
        guard descriptor >= 0 else { return false }
        let payload = [UInt8](repeating: 0x41, count: size)
        _ = payload.withUnsafeBytes { write(descriptor, $0.baseAddress, size) }
        close(descriptor)
        return true
    }

    func testScannerSurvivesAwkwardNamesAndSymlinkLoops() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileManager = FileManager.default

        var written = 1
        try Data(repeating: 0x41, count: 5_000).write(to: root.appendingPathComponent("sub-marker.bin"))
        for name in ["plain.txt", "Gr\u{00FC}\u{00DF}e \u{1F600}.txt", "e\u{0301}.txt", "\u{202E}gnp.exe", String(repeating: "n", count: 255), ".hidden", "with space "] {
            if (try? Data(repeating: 0x41, count: 5_000).write(to: root.appendingPathComponent(name))) != nil { written += 1 }
        }
        createFile(in: root, nameBytes: [0xFF, 0xFE, 0x41], size: 5_000)
        createFile(in: root, nameBytes: [0xC0, 0xAF], size: 5_000)

        let sub = root.appendingPathComponent("sub", isDirectory: true)
        try fileManager.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 5_000).write(to: sub.appendingPathComponent("inner.bin"))
        try fileManager.createSymbolicLink(atPath: root.appendingPathComponent("loop").path, withDestinationPath: ".")
        try fileManager.createSymbolicLink(atPath: sub.appendingPathComponent("up").path, withDestinationPath: "..")
        try fileManager.createSymbolicLink(atPath: root.appendingPathComponent("selfloop").path, withDestinationPath: "selfloop")
        try fileManager.createSymbolicLink(atPath: root.appendingPathComponent("dangling").path, withDestinationPath: "/nonexistent/\u{1F600}")

        let scanner = FileScanner()
        var results: [ScanResult] = []
        for try await result in scanner.scan(root, ignoredNames: []) {
            results.append(result)
        }

        XCTAssertGreaterThanOrEqual(results.count, written + 1, "regular files must still be found")
        XCTAssertTrue(results.contains { $0.path.hasSuffix("/sub/inner.bin") })
        XCTAssertFalse(results.contains { $0.path.contains("/loop/") || $0.path.contains("/up/") }, "symlinks must not be followed")
        XCTAssertLessThan(results.count, 100)
        for result in results {
            XCTAssertGreaterThanOrEqual(result.sizeBytes, 0)
            _ = UnitResolver.resolve(path: result.path, home: root.path)
        }
    }

    // MARK: - Plist / JSON the app reads

    func testJSONAndPlistDecodingRejectGarbageWithoutTrapping() {
        var rng = SplitMix64(state: Self.seed &+ 7)
        let samples: [Data] = [
            Data(), Data("[]".utf8), Data("{".utf8), Data("[{}]".utf8), Data("null".utf8), Data([0xFF, 0xFE, 0x00]),
            Data("[{\"path\":1}]".utf8), Data(String(repeating: "[", count: 5_000).utf8),
            Data("[{\"path\":\"/a\",\"id\":\"not-a-uuid\"}]".utf8),
        ]
        for sample in samples {
            _ = try? JSONDecoder().decode([TrackedPath].self, from: sample)
        }
        for _ in 0..<300 {
            let bytes = (0..<Int.random(in: 0...64, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }
            _ = try? JSONDecoder().decode([TrackedPath].self, from: Data(bytes))
            _ = try? PropertyListSerialization.propertyList(from: Data(bytes), format: nil)
        }
    }
}
