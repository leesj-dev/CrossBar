import Foundation

/// Times as epoch seconds, and what the clock shows for them in the zone a phone asks for.
enum Clock {
    /// The first second after year 9999. Times beyond it are never real.
    static let endOfTime = 253_402_300_800

    static func now() -> Int { Int(Date().timeIntervalSince1970) }

    /// `2026-12-22T10:00:00Z`
    static func utcText(_ time: Int) -> String { text(at(time), offset: 0) + "Z" }

    /// `2026-12-22T19:00:00+09:00`, also `+00:00` for UTC.
    static func localText(_ time: Int, zone: TimeZone) -> String {
        let time = at(time)
        let offset = offset(time, zone)
        // Some zones once were seconds off, which the offset can't say.
        let minutes = (abs(offset) + 30) / 60
        return text(time, offset: offset) + (offset < 0 ? "-" : "+") + two(minutes / 60) + ":" + two(minutes % 60)
    }

    /// Reads an RFC 3339 time and cuts it to seconds. Nil outside of 0..<endOfTime.
    static func parse(_ text: String) -> Int? {
        var text = text
        return text.withUTF8 { parse(utf8: $0) }
    }

    /// The number of the day since 1970 that `time` is in, in UTC.
    static func utcDay(_ time: Int) -> Int { floorDivide(time, 86_400) }

    /// The time zone a phone names, or nil for a name the IANA database doesn't have.
    static func zone(_ name: String) -> TimeZone? {
        // Foundation also takes abbreviations and offsets such as `GMT+9`.
        guard name == "UTC" || name.contains("/") || TimeZone.knownTimeZoneIdentifiers.contains(name) else { return nil }
        return TimeZone(identifier: name)
    }

    /// The day the clock shows at `time`, counted from 1970-01-01.
    static func day(_ time: Int, zone: TimeZone) -> Int {
        let time = at(time)
        return floorDivide(time + offset(time, zone), 86_400)
    }

    /// When the clock shows `hour` o'clock on the day `days` after `day`. A time that is skipped becomes the
    /// first instant after the gap, and one that comes twice the earlier.
    static func local(day: Int, adding days: Int = 0, hour: Int, zone: TimeZone) -> Int {
        // Far more days than any real time has, so that the sums can't overflow.
        let limit = 200_000_000
        var clock = (day.clamped(to: -limit...limit) + days.clamped(to: -limit...limit)) * 86_400 + hour.clamped(to: 0...23) * 3600
        // The offsets that can be in force around this time.
        let offsets = [-172_800, -86_400, 0, 86_400, 172_800].map { offset(clock + $0, zone) }
        // No gap is longer than the day that Samoa once skipped.
        for _ in 0..<2_880 {
            let found = offsets.compactMap { guess in offset(clock - guess, zone) == guess ? clock - guess : nil }
            if let earliest = found.min() { return earliest }
            clock += 60
        }
        return clock - offsets[2]
    }

    static func midnight(_ time: Int, zone: TimeZone) -> Int { local(day: day(time, zone: zone), hour: 0, zone: zone) }

    /// The start of the clock hour that `time` is in.
    static func hour(_ time: Int, zone: TimeZone) -> Int {
        let shown = at(time)
        let past = floorRemainder(shown + offset(shown, zone), 3600)
        let (start, overflow) = time.subtractingReportingOverflow(past)
        return overflow ? Int.min : start
    }

    /// The calendar ends a few hundred thousand years from now. Other times show as 1970.
    private static func at(_ time: Int) -> Int {
        (-8_334_601_228_800...8_210_266_876_799).contains(time) ? time : 0
    }

    private static func offset(_ time: Int, _ zone: TimeZone) -> Int {
        zone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(time)))
    }

    private static func floorDivide(_ value: Int, _ divisor: Int) -> Int {
        value / divisor - (value % divisor < 0 ? 1 : 0)
    }

    private static func floorRemainder(_ value: Int, _ divisor: Int) -> Int {
        let remainder = value % divisor
        return remainder < 0 ? remainder + divisor : remainder
    }

    private static func two(_ number: Int) -> String { number < 10 ? "0\(number)" : "\(number)" }

    /// Date and time of day that a clock `offset` seconds ahead of UTC shows.
    private static func text(_ time: Int, offset: Int) -> String {
        let local = time + offset
        let (year, month, day) = civil(floorDivide(local, 86_400))
        let second = floorRemainder(local, 86_400)
        var years = String(abs(year))
        years = String(repeating: "0", count: max(0, 4 - years.count)) + years
        if year < 0 { years = "-" + years } else if year > 9999 { years = "+" + years }
        return "\(years)-\(two(month))-\(two(day))T\(two(second / 3600)):\(two(second / 60 % 60)):\(two(second % 60))"
    }

    /// The date of a day counted from 1970-01-01, in the Gregorian calendar.
    private static func civil(_ day: Int) -> (year: Int, month: Int, day: Int) {
        // Counted in eras of 400 years that start on 1 March.
        let shifted = day + 719_468
        let era = floorDivide(shifted, 146_097)
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let marchMonth = (5 * dayOfYear + 2) / 153
        let month = marchMonth < 10 ? marchMonth + 3 : marchMonth - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, dayOfYear - (153 * marchMonth + 2) / 5 + 1)
    }

    /// The day counted from 1970-01-01. The reverse of `civil`, for years from 0.
    private static func days(year: Int, month: Int, day: Int) -> Int {
        let year = month <= 2 ? year - 1 : year
        let era = floorDivide(year, 400)
        let yearOfEra = year - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        return era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
    }

    /// `date-time` of RFC 3339, also with a space or small letters, and with the minus sign U+2212 in the offset.
    private static func parse(utf8 text: UnsafeBufferPointer<UInt8>) -> Int? {
        var index = 0
        func take(_ allowed: String) -> UInt8? {
            guard index < text.count, allowed.utf8.contains(text[index]) else { return nil }
            defer { index += 1 }
            return text[index]
        }
        func digit() -> Int? {
            guard index < text.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(text[index]) else { return nil }
            defer { index += 1 }
            return Int(text[index] - UInt8(ascii: "0"))
        }
        func number(_ length: Int) -> Int? {
            var value = 0
            for _ in 0..<length {
                guard let next = digit() else { return nil }
                value = value * 10 + next
            }
            return value
        }

        guard let year = number(4), take("-") != nil, let month = number(2), take("-") != nil, let day = number(2),
              take("Tt ") != nil, let hour = number(2), take(":") != nil, let minute = number(2), take(":") != nil,
              let second = number(2)
        else { return nil }
        guard (1...12).contains(month), day >= 1, hour < 24, minute < 60, second <= 60 else { return nil }
        let date = days(year: year, month: month, day: day)
        // A day the month doesn't have would be one of the next.
        guard civil(date) == (year, month, day) else { return nil }
        if take(".") != nil {
            guard digit() != nil else { return nil }
            while digit() != nil {}
        }

        var offset = 0
        if take("Zz") == nil {
            let sign: Int
            if take("+") != nil {
                sign = 1
            } else if take("-") != nil {
                sign = -1
            } else if text.dropFirst(index).starts(with: "\u{2212}".utf8) {
                sign = -1
                index += 3
            } else {
                return nil
            }
            guard let hours = number(2), take(":") != nil, let minutes = number(2), hours < 24, minutes < 60 else { return nil }
            offset = sign * (hours * 3600 + minutes * 60)
        }
        guard index == text.count else { return nil }
        // A leap second counts as the second before it.
        let time = date * 86_400 + hour * 3600 + minute * 60 + min(second, 59) - offset
        return (0..<endOfTime).contains(time) ? time : nil
    }
}

extension Int {
    fileprivate func clamped(to range: ClosedRange<Int>) -> Int { Swift.min(Swift.max(self, range.lowerBound), range.upperBound) }
}
