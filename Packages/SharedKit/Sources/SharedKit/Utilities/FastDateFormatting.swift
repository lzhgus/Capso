import Foundation
import os

/// Zero-allocation Gregorian date decomposition & ASCII formatting helpers.
/// Respects `TimeZone.current` and falls back cleanly when the user's calendar
/// is non-Gregorian.
internal enum FastDateFormatting {
    struct Parts {
        let year: Int
        let month: Int
        let day: Int
        let hour: Int
        let minute: Int
        let second: Int
        let gmtOffsetSeconds: Int
    }

    private struct CalendarCache: Sendable {
        var initialized = false
        var isGregorian = true
    }

    private static let calendarCache = OSAllocatedUnfairLock(initialState: CalendarCache())

    static var isCurrentCalendarGregorian: Bool {
        calendarCache.withLock { state in
            if !state.initialized {
                state.initialized = true
                state.isGregorian = Calendar.current.identifier == .gregorian
                NotificationCenter.default.addObserver(
                    forName: NSLocale.currentLocaleDidChangeNotification,
                    object: nil,
                    queue: nil
                ) { _ in
                    calendarCache.withLock {
                        $0.isGregorian = Calendar.current.identifier == .gregorian
                    }
                }
            }
            return state.isGregorian
        }
    }

    /// Howard Hinnant's `civil_from_days` algorithm (exact for all proleptic Gregorian dates).
    @inline(__always)
    static func civilFromDays(_ daysSinceEpoch: Int64) -> (year: Int, month: Int, day: Int) {
        let z = daysSinceEpoch + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = UInt64(z - era * 146_097)
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let y = Int64(yoe) + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        let year = y + (m <= 2 ? 1 : 0)
        return (Int(year), Int(m), Int(d))
    }

    /// Decomposes `date` in `TimeZone.current` into Gregorian calendar parts.
    /// Returns `nil` if the year cannot be formatted as a 4-digit non-negative year.
    @inline(__always)
    static func localParts(for date: Date) -> Parts? {
        let ts = date.timeIntervalSince1970
        guard ts.isFinite else { return nil }
        let sec = Int64(floor(ts))
        let offset = TimeZone.current.secondsFromGMT(for: date)
        let localSec = sec + Int64(offset)

        var days = localSec / 86_400
        var rem = localSec % 86_400
        if rem < 0 {
            rem += 86_400
            days -= 1
        }
        let (year, month, day) = civilFromDays(days)
        guard year >= 0, year <= 9999 else { return nil }
        let hour = Int(rem / 3600)
        let minSec = Int(rem % 3600)
        return Parts(
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minSec / 60,
            second: minSec % 60,
            gmtOffsetSeconds: offset
        )
    }

    @inline(__always)
    static func append2Digits(_ value: Int, to buffer: inout [UInt8]) {
        buffer.append(UInt8(48 &+ (value / 10)))
        buffer.append(UInt8(48 &+ (value % 10)))
    }

    @inline(__always)
    static func append3Digits(_ value: Int, to buffer: inout [UInt8]) {
        buffer.append(UInt8(48 &+ (value / 100)))
        buffer.append(UInt8(48 &+ ((value / 10) % 10)))
        buffer.append(UInt8(48 &+ (value % 10)))
    }

    @inline(__always)
    static func append4Digits(_ value: Int, to buffer: inout [UInt8]) {
        buffer.append(UInt8(48 &+ (value / 1000)))
        buffer.append(UInt8(48 &+ ((value / 100) % 10)))
        buffer.append(UInt8(48 &+ ((value / 10) % 10)))
        buffer.append(UInt8(48 &+ (value % 10)))
    }

    /// Appends `YYYY-MM-DDTHH:MM:SS.sssZ` (UTC) directly into `buffer`.
    @inline(__always)
    static func appendUTCISO8601Milliseconds(_ unixTimestamp: TimeInterval, to buffer: inout [UInt8]) {
        let totalMillis = Int64(floor(unixTimestamp * 1000.0))
        var sec = totalMillis / 1000
        var ms = Int(totalMillis % 1000)
        if ms < 0 {
            ms += 1000
            sec -= 1
        }
        var days = sec / 86_400
        var rem = sec % 86_400
        if rem < 0 {
            rem += 86_400
            days -= 1
        }
        let (year, month, day) = civilFromDays(days)
        let clampedYear = min(max(year, 0), 9999)
        let hour = Int(rem / 3600)
        let minSec = Int(rem % 3600)
        let minute = minSec / 60
        let second = minSec % 60

        append4Digits(clampedYear, to: &buffer)
        buffer.append(0x2D) // '-'
        append2Digits(month, to: &buffer)
        buffer.append(0x2D) // '-'
        append2Digits(day, to: &buffer)
        buffer.append(0x54) // 'T'
        append2Digits(hour, to: &buffer)
        buffer.append(0x3A) // ':'
        append2Digits(minute, to: &buffer)
        buffer.append(0x3A) // ':'
        append2Digits(second, to: &buffer)
        buffer.append(0x2E) // '.'
        append3Digits(ms, to: &buffer)
        buffer.append(0x5A) // 'Z'
    }

    @inline(__always)
    static func appendDateYYYYMMDD(_ parts: Parts, to buffer: inout [UInt8]) {
        append4Digits(parts.year, to: &buffer)
        buffer.append(0x2D) // '-'
        append2Digits(parts.month, to: &buffer)
        buffer.append(0x2D) // '-'
        append2Digits(parts.day, to: &buffer)
    }

    @inline(__always)
    static func appendTimeHHDotMMDotSS(_ parts: Parts, to buffer: inout [UInt8]) {
        append2Digits(parts.hour, to: &buffer)
        buffer.append(0x2E) // '.'
        append2Digits(parts.minute, to: &buffer)
        buffer.append(0x2E) // '.'
        append2Digits(parts.second, to: &buffer)
    }

    @inline(__always)
    static func appendTimeHHColonMMColonSS(_ parts: Parts, to buffer: inout [UInt8]) {
        append2Digits(parts.hour, to: &buffer)
        buffer.append(0x3A) // ':'
        append2Digits(parts.minute, to: &buffer)
        buffer.append(0x3A) // ':'
        append2Digits(parts.second, to: &buffer)
    }

    @inline(__always)
    static func appendYearMonth(_ parts: Parts, to buffer: inout [UInt8]) {
        append4Digits(parts.year, to: &buffer)
        buffer.append(0x2D) // '-'
        append2Digits(parts.month, to: &buffer)
    }

    /// Appends ISO-8601 timezone offset (`Z` or `+HH:MM` / `-HH:MM`, matching `ZZZZZ`).
    @inline(__always)
    static func appendISOOffset(_ offsetSeconds: Int, to buffer: inout [UInt8]) {
        if offsetSeconds == 0 {
            buffer.append(0x5A) // 'Z'
            return
        }
        let absOffset = offsetSeconds < 0 ? -offsetSeconds : offsetSeconds
        buffer.append(offsetSeconds < 0 ? 0x2D : 0x2B) // '-' or '+'
        let hours = absOffset / 3600
        let minutes = (absOffset % 3600) / 60
        append2Digits(hours, to: &buffer)
        buffer.append(0x3A) // ':'
        append2Digits(minutes, to: &buffer)
    }
}
