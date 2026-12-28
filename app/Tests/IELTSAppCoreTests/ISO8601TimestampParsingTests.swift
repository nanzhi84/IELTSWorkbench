import Foundation
import IELTSData
import XCTest

final class ISO8601TimestampParsingTests: XCTestCase {
    private static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func makeUTCDate(
        year: Int,
        month: Int,
        day: Int,
        hour: Int = 0,
        minute: Int = 0,
        second: Int = 0,
        fractionalSeconds: Double = 0
    ) throws -> Date {
        let comps = DateComponents(
            calendar: Self.utcCalendar,
            timeZone: Self.utcCalendar.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        )
        let base = try XCTUnwrap(Self.utcCalendar.date(from: comps))
        return base.addingTimeInterval(fractionalSeconds)
    }

    func testStudyClipParseLocalTimestampISO8601AndLocalFallbacks() throws {
        let cal = Self.utcCalendar
        let wholeExpected = try makeUTCDate(year: 2026, month: 4, day: 18, hour: 12, minute: 34, second: 56)
        let frac3Expected = try makeUTCDate(year: 2026, month: 4, day: 18, hour: 12, minute: 34, second: 56, fractionalSeconds: 0.789)
        let frac1Expected = try makeUTCDate(year: 2026, month: 4, day: 18, hour: 12, minute: 34, second: 56, fractionalSeconds: 0.5)
        let frac6Expected = try makeUTCDate(year: 2026, month: 4, day: 18, hour: 12, minute: 34, second: 56, fractionalSeconds: 0.123456)

        // UTC whole seconds and variable fractional digits
        let parsedWhole = try XCTUnwrap(StudyClipConsolidationEngine.parseLocalTimestamp("2026-04-18T12:34:56Z", calendar: cal))
        XCTAssertEqual(parsedWhole.timeIntervalSince1970, wholeExpected.timeIntervalSince1970, accuracy: 0.0001)

        let parsedFrac3 = try XCTUnwrap(StudyClipConsolidationEngine.parseLocalTimestamp("2026-04-18T12:34:56.789Z", calendar: cal))
        XCTAssertEqual(parsedFrac3.timeIntervalSince1970, frac3Expected.timeIntervalSince1970, accuracy: 0.0001)

        let parsedFrac1 = try XCTUnwrap(StudyClipConsolidationEngine.parseLocalTimestamp("2026-04-18T12:34:56.5Z", calendar: cal))
        XCTAssertEqual(parsedFrac1.timeIntervalSince1970, frac1Expected.timeIntervalSince1970, accuracy: 0.0001)

        let parsedFrac6 = try XCTUnwrap(StudyClipConsolidationEngine.parseLocalTimestamp("2026-04-18T12:34:56.123456Z", calendar: cal))
        XCTAssertEqual(parsedFrac6.timeIntervalSince1970, frac6Expected.timeIntervalSince1970, accuracy: 0.0001)

        // Signed colon offsets (+08:00 and -05:00) and colonless offset (+0800)
        let parsedPlus8 = try XCTUnwrap(StudyClipConsolidationEngine.parseLocalTimestamp("2026-04-18T20:34:56+08:00", calendar: cal))
        XCTAssertEqual(parsedPlus8.timeIntervalSince1970, wholeExpected.timeIntervalSince1970, accuracy: 0.0001)

        let parsedPlus8Frac = try XCTUnwrap(StudyClipConsolidationEngine.parseLocalTimestamp("2026-04-18T20:34:56.789+08:00", calendar: cal))
        XCTAssertEqual(parsedPlus8Frac.timeIntervalSince1970, frac3Expected.timeIntervalSince1970, accuracy: 0.0001)

        let parsedMinus5 = try XCTUnwrap(StudyClipConsolidationEngine.parseLocalTimestamp("2026-04-18T07:34:56-05:00", calendar: cal))
        XCTAssertEqual(parsedMinus5.timeIntervalSince1970, wholeExpected.timeIntervalSince1970, accuracy: 0.0001)

        let parsedColonless = try XCTUnwrap(StudyClipConsolidationEngine.parseLocalTimestamp("2026-04-18T20:34:56+0800", calendar: cal))
        XCTAssertEqual(parsedColonless.timeIntervalSince1970, wholeExpected.timeIntervalSince1970, accuracy: 0.0001)

        let parsedColonlessFrac = try XCTUnwrap(StudyClipConsolidationEngine.parseLocalTimestamp("2026-04-18T20:34:56.789+0800", calendar: cal))
        XCTAssertEqual(parsedColonlessFrac.timeIntervalSince1970, frac3Expected.timeIntervalSince1970, accuracy: 0.0001)

        // Leading/trailing whitespace trimming
        let parsedTrimmed = try XCTUnwrap(StudyClipConsolidationEngine.parseLocalTimestamp("  \t2026-04-18T12:34:56.789Z \n", calendar: cal))
        XCTAssertEqual(parsedTrimmed.timeIntervalSince1970, frac3Expected.timeIntervalSince1970, accuracy: 0.0001)

        // Local SQLite / date-only timestamps still work via fast path
        let parsedLocal = try XCTUnwrap(StudyClipConsolidationEngine.parseLocalTimestamp("2026-04-18 12:34:56", calendar: cal))
        XCTAssertEqual(parsedLocal.timeIntervalSince1970, wholeExpected.timeIntervalSince1970, accuracy: 0.0001)

        let dateOnlyExpected = try makeUTCDate(year: 2026, month: 4, day: 18)
        let parsedDateOnly = try XCTUnwrap(StudyClipConsolidationEngine.parseLocalTimestamp("2026-04-18", calendar: cal))
        XCTAssertEqual(parsedDateOnly.timeIntervalSince1970, dateOnlyExpected.timeIntervalSince1970, accuracy: 0.0001)

        // Invalid strings return nil
        XCTAssertNil(StudyClipConsolidationEngine.parseLocalTimestamp(nil, calendar: cal))
        XCTAssertNil(StudyClipConsolidationEngine.parseLocalTimestamp("", calendar: cal))
        XCTAssertNil(StudyClipConsolidationEngine.parseLocalTimestamp("   ", calendar: cal))
        XCTAssertNil(StudyClipConsolidationEngine.parseLocalTimestamp("not-a-timestamp", calendar: cal))
        XCTAssertNil(StudyClipConsolidationEngine.parseLocalTimestamp("2026-13-40T12:34:56Z", calendar: cal))
        XCTAssertNil(StudyClipConsolidationEngine.parseLocalTimestamp("2026-04-18T12:34:56+99:99", calendar: cal))
        XCTAssertNil(StudyClipConsolidationEngine.parseLocalTimestamp("2026-04-18T12:34:56.Z", calendar: cal))
    }

    func testObsTimestampParseISO8601() throws {
        let wholeExpected = try makeUTCDate(year: 2026, month: 4, day: 18, hour: 12, minute: 34, second: 56)
        let frac3Expected = try makeUTCDate(year: 2026, month: 4, day: 18, hour: 12, minute: 34, second: 56, fractionalSeconds: 0.789)
        let frac1Expected = try makeUTCDate(year: 2026, month: 4, day: 18, hour: 12, minute: 34, second: 56, fractionalSeconds: 0.5)
        let frac6Expected = try makeUTCDate(year: 2026, month: 4, day: 18, hour: 12, minute: 34, second: 56, fractionalSeconds: 0.123456)

        // UTC whole seconds and variable fractional digits
        let parsedWhole = try XCTUnwrap(ObsTimestamp.parseISO8601("2026-04-18T12:34:56Z"))
        XCTAssertEqual(parsedWhole.timeIntervalSince1970, wholeExpected.timeIntervalSince1970, accuracy: 0.0001)

        let parsedFrac3 = try XCTUnwrap(ObsTimestamp.parseISO8601("2026-04-18T12:34:56.789Z"))
        XCTAssertEqual(parsedFrac3.timeIntervalSince1970, frac3Expected.timeIntervalSince1970, accuracy: 0.0001)

        let parsedFrac1 = try XCTUnwrap(ObsTimestamp.parseISO8601("2026-04-18T12:34:56.5Z"))
        XCTAssertEqual(parsedFrac1.timeIntervalSince1970, frac1Expected.timeIntervalSince1970, accuracy: 0.0001)

        let parsedFrac6 = try XCTUnwrap(ObsTimestamp.parseISO8601("2026-04-18T12:34:56.123456Z"))
        XCTAssertEqual(parsedFrac6.timeIntervalSince1970, frac6Expected.timeIntervalSince1970, accuracy: 0.0001)

        // Signed colon offsets (+08:00 and -05:00) and colonless offset (+0800)
        let parsedPlus8 = try XCTUnwrap(ObsTimestamp.parseISO8601("2026-04-18T20:34:56+08:00"))
        XCTAssertEqual(parsedPlus8.timeIntervalSince1970, wholeExpected.timeIntervalSince1970, accuracy: 0.0001)

        let parsedPlus8Frac = try XCTUnwrap(ObsTimestamp.parseISO8601("2026-04-18T20:34:56.789+08:00"))
        XCTAssertEqual(parsedPlus8Frac.timeIntervalSince1970, frac3Expected.timeIntervalSince1970, accuracy: 0.0001)

        let parsedMinus5 = try XCTUnwrap(ObsTimestamp.parseISO8601("2026-04-18T07:34:56-05:00"))
        XCTAssertEqual(parsedMinus5.timeIntervalSince1970, wholeExpected.timeIntervalSince1970, accuracy: 0.0001)

        let parsedColonless = try XCTUnwrap(ObsTimestamp.parseISO8601("2026-04-18T20:34:56+0800"))
        XCTAssertEqual(parsedColonless.timeIntervalSince1970, wholeExpected.timeIntervalSince1970, accuracy: 0.0001)

        let parsedColonlessFrac = try XCTUnwrap(ObsTimestamp.parseISO8601("2026-04-18T20:34:56.789+0800"))
        XCTAssertEqual(parsedColonlessFrac.timeIntervalSince1970, frac3Expected.timeIntervalSince1970, accuracy: 0.0001)

        // Whitespace trimming
        let parsedTrimmed = try XCTUnwrap(ObsTimestamp.parseISO8601("  \t 2026-04-18T12:34:56.789Z \n "))
        XCTAssertEqual(parsedTrimmed.timeIntervalSince1970, frac3Expected.timeIntervalSince1970, accuracy: 0.0001)

        // Round-trip with formatISO8601
        let formatted = ObsTimestamp.formatISO8601(frac3Expected)
        let roundTripped = try XCTUnwrap(ObsTimestamp.parseISO8601(formatted))
        XCTAssertEqual(roundTripped.timeIntervalSince1970, frac3Expected.timeIntervalSince1970, accuracy: 0.001)

        // Invalid and timezone-less strings must return nil
        XCTAssertNil(ObsTimestamp.parseISO8601(""))
        XCTAssertNil(ObsTimestamp.parseISO8601("   \n\t  "))
        XCTAssertNil(ObsTimestamp.parseISO8601("not-a-timestamp"))
        XCTAssertNil(ObsTimestamp.parseISO8601("2026-04-18T12:34:56"))
        XCTAssertNil(ObsTimestamp.parseISO8601("2026-04-18 12:34:56"))
        XCTAssertNil(ObsTimestamp.parseISO8601("2026-13-40T12:34:56Z"))
        XCTAssertNil(ObsTimestamp.parseISO8601("2026-04-18T12:34:56+99:99"))
        XCTAssertNil(ObsTimestamp.parseISO8601("2026-04-18T12:34:56.Z"))
    }

    func testObsTimestampSQLiteLocalTimeStringFromISO8601() throws {
        let expectedDate = try makeUTCDate(year: 2026, month: 4, day: 18, hour: 12, minute: 34, second: 56)
        let expectedLocalString = ObsTimestamp.formatSQLiteLocalTime(expectedDate)

        XCTAssertEqual(ObsTimestamp.sqliteLocalTimeString(fromISO8601: "2026-04-18T12:34:56Z"), expectedLocalString)
        XCTAssertEqual(ObsTimestamp.sqliteLocalTimeString(fromISO8601: "2026-04-18T12:34:56.789Z"), expectedLocalString)
        XCTAssertEqual(ObsTimestamp.sqliteLocalTimeString(fromISO8601: "2026-04-18T20:34:56+08:00"), expectedLocalString)
        XCTAssertEqual(ObsTimestamp.sqliteLocalTimeString(fromISO8601: "2026-04-18T07:34:56.250-05:00"), expectedLocalString)
        XCTAssertEqual(ObsTimestamp.sqliteLocalTimeString(fromISO8601: "  2026-04-18T20:34:56+0800 \n"), expectedLocalString)

        // Invalid or timezone-less strings fall back to trimmed original string
        XCTAssertEqual(ObsTimestamp.sqliteLocalTimeString(fromISO8601: "  2026-04-18 12:34:56  "), "2026-04-18 12:34:56")
        XCTAssertEqual(ObsTimestamp.sqliteLocalTimeString(fromISO8601: "  not-a-date \n"), "not-a-date")
        XCTAssertEqual(ObsTimestamp.sqliteLocalTimeString(fromISO8601: "   "), "")
    }
}
