import XCTest
@testable import Prunr

/// B3: edge cases of the text that states how much changed: `formattedBytes`,
/// `signedBytes`, `spokenChangeAmount`, the header's `WeeklyChange` amount and
/// `SmallerChanges.label`.
final class GrowthTextFormatTests: XCTestCase {
    private let minus = "\u{2212}"

    // MARK: - formattedBytes

    func testZeroAndSmallValuesAreBytes() {
        XCTAssertEqual(formattedBytes(0), "0 B")
        XCTAssertEqual(formattedBytes(1), "1 B")
        XCTAssertEqual(formattedBytes(999), "999 B")
    }

    func testUnitBoundariesUseDecimalUnits() {
        XCTAssertEqual(formattedBytes(1_000), "1 KB")
        XCTAssertEqual(formattedBytes(1_000_000), "1 MB")
        XCTAssertEqual(formattedBytes(1_000_000_000), "1.0 GB")
        XCTAssertEqual(formattedBytes(1_000_000_000_000), "1.0 TB")
        // One below each boundary stays in the smaller unit.
        XCTAssertEqual(formattedBytes(999_000), "999 KB")
        XCTAssertEqual(formattedBytes(999_000_000), "999 MB")
        XCTAssertEqual(formattedBytes(999_000_000_000), "999.0 GB")
    }

    func testRoundingAwayFromTies() {
        XCTAssertEqual(formattedBytes(1_499), "1 KB")
        XCTAssertEqual(formattedBytes(1_501), "2 KB")
        XCTAssertEqual(formattedBytes(1_260_000_000), "1.3 GB")
        XCTAssertEqual(formattedBytes(1_240_000_000), "1.2 GB")
        XCTAssertEqual(formattedBytes(7_300_000_000), "7.3 GB")
        XCTAssertEqual(formattedBytes(27_600_000_000), "27.6 GB")
        XCTAssertEqual(formattedBytes(1_960_000_000_000), "2.0 TB")
    }

    func testHugeValuesStayInTerabytes() {
        XCTAssertEqual(formattedBytes(1_500_000_000_000), "1.5 TB")
        XCTAssertEqual(formattedBytes(250_000_000_000_000), "250.0 TB")
        XCTAssertEqual(formattedBytes(Int64.max), "9223372.0 TB")
    }

    func testNegativeValuesKeepTheirUnitAndSign() {
        XCTAssertEqual(formattedBytes(-1), "-1 B")
        XCTAssertEqual(formattedBytes(-1_501), "-2 KB")
        XCTAssertEqual(formattedBytes(-3_000_000), "-3 MB")
        XCTAssertEqual(formattedBytes(-7_300_000_000), "-7.3 GB")
        XCTAssertEqual(formattedBytes(-2_000_000_000_000), "-2.0 TB")
    }

    /// Known quirk, written down as an expected failure: a value just under a
    /// unit boundary rounds up to "1000 <unit>" instead of rolling into the next
    /// unit. Cosmetic (a number a user sees only when a change lands inside the
    /// last 0.05% below a boundary). The tests flip red once formattedBytes
    /// rolls over, which is the cue to delete the expectation.
    func testJustBelowAUnitBoundaryShouldRollOver() {
        XCTExpectFailure("formattedBytes prints 1000 KB / 1000 MB / 1000.0 GB just below the next unit") {
            XCTAssertEqual(formattedBytes(999_999), "1 MB")
            XCTAssertEqual(formattedBytes(999_999_999), "1.0 GB")
            XCTAssertEqual(formattedBytes(999_999_999_999), "1.0 TB")
        }
    }

    // MARK: - signedBytes and spokenChangeAmount

    func testSignedBytesUsesATrueMinusAndAPlus() {
        XCTAssertEqual(signedBytes(48_000_000_000), "+48.0 GB")
        XCTAssertEqual(signedBytes(-3_000_000_000), "\(minus)3.0 GB")
        XCTAssertEqual(signedBytes(1), "+1 B")
        XCTAssertEqual(signedBytes(-1), "\(minus)1 B")
        XCTAssertEqual(signedBytes(5_000_000_000_000), "+5.0 TB")
        // Zero has no direction; the header never asks for it (`.none`), but the
        // row helper must not crash or print a minus.
        XCTAssertEqual(signedBytes(0), "+0 B")
        XCTAssertFalse(signedBytes(-5).contains("-"), "ASCII hyphen must not appear in amounts")
    }

    func testSpokenChangeAmountNamesTheDirection() {
        XCTAssertEqual(spokenChangeAmount(27_600_000_000), "up 27.6 GB")
        XCTAssertEqual(spokenChangeAmount(-4_000_000_000), "down 4.0 GB")
        XCTAssertEqual(spokenChangeAmount(2_000), "up 2 KB")
        XCTAssertEqual(spokenChangeAmount(0), "up 0 B", "zero reads as up; callers never pass it")
    }

    // MARK: - Weekly header

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func feed(net: Int64, watchingSince: Date? = nil) -> ChangeFeed {
        ChangeFeed(days: [], weekNetBytes: net, watchingSince: watchingSince ?? now.addingTimeInterval(-10 * 86_400))
    }

    func testWeeklyChangeFloorIsOneMebibyteInBothDirections() {
        let floor = GrowthJournalService.presentationFloorBytes
        XCTAssertEqual(floor, 1_048_576)
        XCTAssertEqual(WeeklyChange(.loaded(feed(net: 0)), now: now), .none)
        XCTAssertEqual(WeeklyChange(.loaded(feed(net: floor - 1)), now: now), .none)
        XCTAssertEqual(WeeklyChange(.loaded(feed(net: -(floor - 1))), now: now), .none)
        XCTAssertEqual(WeeklyChange(.loaded(feed(net: floor)), now: now), .bytes(floor))
        XCTAssertEqual(WeeklyChange(.loaded(feed(net: -floor)), now: now), .bytes(-floor))
    }

    func testWeeklyChangeAmountText() {
        XCTAssertEqual(WeeklyChange(.loaded(feed(net: 48_000_000_000)), now: now).amountText, "+48.0 GB")
        XCTAssertEqual(WeeklyChange(.loaded(feed(net: -3_000_000_000)), now: now).amountText, "\(minus)3.0 GB")
        XCTAssertEqual(WeeklyChange(.loaded(feed(net: 3_000_000_000_000)), now: now).amountText, "+3.0 TB")
        XCTAssertNil(WeeklyChange(.loaded(feed(net: 10)), now: now).amountText, "below the floor: no amount, the header says No change")
    }

    func testUnknownStatesNeverReadAsZero() {
        XCTAssertEqual(WeeklyChange(nil, now: now), .unknown)
        XCTAssertEqual(WeeklyChange(.failed, now: now), .unknown)
        XCTAssertEqual(WeeklyChange(nil, now: now).amountText, "\u{2014}")
        // Day one: watching for under 24 hours, no rows.
        let dayOne = feed(net: 9_000_000_000, watchingSince: now.addingTimeInterval(-3_600))
        XCTAssertEqual(WeeklyChange(.loaded(dayOne), now: now), .unknown)
        XCTAssertEqual(WeeklyChange(.loaded(.empty), now: now), .unknown)
    }

    func testHugeWeeklyTotalsDoNotOverflowTheText() {
        XCTAssertEqual(WeeklyChange(.loaded(feed(net: Int64.max)), now: now).amountText, "+9223372.0 TB")
        XCTAssertEqual(WeeklyChange(.loaded(feed(net: Int64.min + 1)), now: now).amountText, "\(minus)9223372.0 TB")
    }

    func testInt64ExtremesDoNotTrapAndTypicalValuesAreUnchanged() {
        XCTAssertEqual(clampedAbs(Int64.min), Int64.max)
        XCTAssertEqual(clampedAbs(Int64.max), Int64.max)
        XCTAssertEqual(clampedAbs(-5_000_000), 5_000_000)
        XCTAssertEqual(clampedAbs(5_000_000), 5_000_000)
        XCTAssertEqual(signedBytes(Int64.min), "\(minus)9223372.0 TB")
        XCTAssertEqual(signedBytes(Int64.max), "+9223372.0 TB")
        XCTAssertEqual(spokenChangeAmount(Int64.min), "down 9223372.0 TB")
        XCTAssertEqual(spokenChangeAmount(Int64.max), "up 9223372.0 TB")
        XCTAssertEqual(signedBytes(-5_000_000), "\(minus)5 MB")
        XCTAssertEqual(signedBytes(5_000_000), "+5 MB")
        XCTAssertEqual(spokenChangeAmount(-5_000_000), "down 5 MB")
        XCTAssertEqual(spokenChangeAmount(5_000_000), "up 5 MB")
        XCTAssertEqual(WeeklyChange(.loaded(feed(net: Int64.min)), now: now).amountText, "\(minus)9223372.0 TB")
    }

    // MARK: - Smaller changes label

    func testSmallerChangesLabelPluralisesAndRejectsEmpty() {
        XCTAssertEqual(SmallerChanges(count: 1, netBytes: 5)?.label, "in 1 smaller change")
        XCTAssertEqual(SmallerChanges(count: 2, netBytes: -5)?.label, "in 2 smaller changes")
        XCTAssertEqual(SmallerChanges(count: 1_000, netBytes: 1)?.label, "in 1000 smaller changes")
        XCTAssertNil(SmallerChanges(count: 0, netBytes: 5))
        XCTAssertNil(SmallerChanges(count: 3, netBytes: 0), "a net-zero pile has nothing to say")
        XCTAssertNil(SmallerChanges(count: -1, netBytes: 5))
    }
}
