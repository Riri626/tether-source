import Foundation

/// Reads dates and times in short notes with plain rules, no AI: "Jan 7", "7 Jan", "1/7", "the 7th", "8 am".
/// Anything it can't be sure of (ranges like "Jan 7-9", a bare "at 8") it leaves unread.
enum DateWords {
    /// How this Mac writes dates: 1/7 is January 7 in some places and July 1 in others.
    struct Region: Equatable, Sendable {
        var dayFirst = false
        var twelveHour = true

        static var mac: Region { of(.current) }

        static func of(_ l: Locale) -> Region {
            let date = DateFormatter.dateFormat(fromTemplate: "Md", options: 0, locale: l) ?? "M/d"
            let time = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: l) ?? "h a"
            let d = date.firstIndex(of: "d"), m = date.firstIndex(where: { $0 == "M" || $0 == "L" })
            return Region(dayFirst: d.flatMap { d in m.map { d < $0 } } ?? false, twelveHour: time.contains("a"))
        }
    }

    enum Piece { case weekday, month, monthNumber, day, ordinal, year }

    struct Day {
        let day: Int
        let month: Int?
        let year: Int?
        let range: NSRange
        /// The parts as written, so a new date can be put in the same style.
        let pieces: [(piece: Piece, range: NSRange)]

        /// Could be the same day: "the 7th" and "Jan 7" don't contradict each other.
        func fits(_ o: Day) -> Bool {
            day == o.day && (month == nil || o.month == nil || month == o.month) && (year == nil || o.year == nil || year == o.year)
        }
    }

    struct Clock: Equatable { var hour: Int; var minute: Int }
    struct Time { let clock: Clock; let range: NSRange }

    // MARK: Reading

    private static let months = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
    private static let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
    private static let mon = #"(?<mon>jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sept?(?:ember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\b\.?"#
    private static let wdName = #"\b(?<wd>(?:mon|tues?|wed(?:nes)?|thu(?:rs?)?|fri|sat(?:ur)?|sun)(?:day)?)\b\.?,?\s+(?:the\s+)?"#
    private static let wd = "(?:" + wdName + ")?"
    private static let ord = #"(?<ord>st|nd|rd|th)?"#
    private static let year = #"(?:,?\s+(?<y>20\d\d)\b)?"#
    private static let start = #"(?<![\d/.:\-–])"#
    /// "Jan 7 and 9", "Jan 7th-9th": more days than one. A time after it is fine: "Jan 7 to 8 pm".
    private static let noMore = #"(?!\s?(?:[-–—&,]|to|and|or|through|thru|until)\s?\d{1,2}(?:st|nd|rd|th)?\b(?!\s?(?:am|pm|a\.m|p\.m)|[:/.]\d|\s+(?:[a-z]*\s+)?(?:people|students|pages|questions|minutes|hours)))"#
    private static let noneBefore = #"(?<!\d\s?[-–—&]\s?)(?<!\d(?:st|nd|rd|th)?\s(?:to|and|or)\s)"#
    private static let noRange = #"(?![\d/]|:\d|\s?[-–—]\s?\d)"#

    /// Earlier ones win where two overlap.
    private static let dayPatterns: [NSRegularExpression] = [
        #"\b(?<y>20\d\d)-(?<m>\d\d)-(?<d>\d\d)\b"#,
        // "7 Jan 8" can't be told apart, unless the 8 is a time.
        wd + start + noneBefore + #"\b(?<d>\d{1,2})"# + ord + #"(?:\s+of)?\s+"# + mon + year + #"(?!,?\s+\d{1,2}(?:st|nd|rd|th)?\b(?!\s?(?:am|pm|a\.m|p\.m)|:\d))"#,
        wd + #"\b"# + mon + #"\s+(?:the\s+)?(?<d>\d{1,2})(?!\d)(?<ord>st|nd|rd|th)?+"# + noRange + noMore + #"(?!\s?(?:am|pm)\b)"# + year,
        wd + start + #"\b(?<a>\d{1,2})/(?<b>\d{1,2})(?:/(?<y>20\d\d|\d\d))?"# + noRange + #"(?!\s+of\b|\s?%)"#,
        start + #"\b(?<d>\d{1,2})\.(?<m>\d{1,2})\.(?<y>20\d\d)\b"#,
        // "the 7th", but not "the 7th grade".
        "(?:" + wdName + #"|(?<=\b(?:the|on|by|is|until|before|after|due)\s))(?<d>\d{1,2})(?<ord>st|nd|rd|th)\b(?!\s?(?:,|and|or|&|to|[-–—])\s?(?:the\s)?\d{1,2}(?:st|nd|rd|th)\b)(?=\s*(?:$|[.,;:!?)]|\d)|\s+(?:at|by|and|but|not|instead|from|for|around|in the)\b)"#,
    ].map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    private static let clockTime = try! NSRegularExpression(
        pattern: #"(?<![\d:./\-–])(?<!\d\s?[-–]\s?)\b(?<h>\d{1,2})(?::(?<min>\d\d))?(?:\s?(?<ap>am|pm|a\.m\.?|p\.m\.?)(?![a-z])|(?<=:\d\d)(?![\d:]))|\b(?<word>noon|midnight)\b"#,
        options: .caseInsensitive)

    static func days(in text: String, region: Region = .mac) -> [Day] {
        let s = text as NSString
        var found: [Day] = []
        for p in dayPatterns {
            for m in p.matches(in: text, range: NSRange(location: 0, length: s.length)) {
                guard !found.contains(where: { NSIntersectionRange($0.range, m.range).length > 0 }), let d = day(m, s, region) else { continue }
                found.append(d)
            }
        }
        return found.sorted { $0.range.location < $1.range.location }
    }

    private static func day(_ m: NSTextCheckingResult, _ s: NSString, _ region: Region) -> Day? {
        func part(_ name: String) -> (text: String, range: NSRange)? {
            let r = m.range(withName: name)
            return r.location == NSNotFound ? nil : (s.substring(with: r), r)
        }
        var pieces: [(piece: Piece, range: NSRange)] = []
        func number(_ name: String, _ p: Piece) -> Int? { part(name).flatMap { pieces.append((p, $0.range)); return Int($0.text) } }
        if let w = part("wd") { pieces.append((.weekday, w.range)) }
        if let o = part("ord") { pieces.append((.ordinal, o.range)) }
        var day = number("d", .day), month = number("m", .monthNumber)
        let year = number("y", .year).map { $0 < 100 ? 2000 + $0 : $0 }
        if let n = part("mon") {
            pieces.append((.month, n.range))
            month = months.firstIndex { $0.hasPrefix(n.text.lowercased().prefix(3)) }.map { $0 + 1 }
        }
        if part("a") != nil {
            if s.substring(with: m.range).hasSuffix("24/7") { return nil }
            if region.dayFirst { day = number("a", .day); month = number("b", .monthNumber) } else { month = number("a", .monthNumber); day = number("b", .day) }
        }
        guard let day, (1...31).contains(day) else { return nil }
        if let month { guard (1...12).contains(month), day <= [31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1] else { return nil } }
        return Day(day: day, month: month, year: year, range: m.range, pieces: pieces)
    }

    static func times(in text: String, region: Region = .mac) -> [Time] {
        let s = text as NSString
        return clockTime.matches(in: text, range: NSRange(location: 0, length: s.length)).compactMap { m in
            func part(_ n: String) -> String? { let r = m.range(withName: n); return r.location == NSNotFound ? nil : s.substring(with: r).lowercased() }
            if let w = part("word") { return Time(clock: Clock(hour: w == "noon" ? 12 : 0, minute: 0), range: m.range) }
            guard let h = part("h"), var hour = Int(h) else { return nil }
            let minute = part("min").flatMap(Int.init) ?? 0
            guard minute < 60 else { return nil }
            if let ap = part("ap") {
                guard (1...12).contains(hour) else { return nil }
                hour = hour % 12 + (ap.hasPrefix("p") ? 12 : 0)
            } else if hour > 23 || (region.twelveHour && hour < 13 && !h.hasPrefix("0")) { return nil }   // "8:30": morning or evening?
            return Time(clock: Clock(hour: hour, minute: minute), range: m.range)
        }
    }

    // MARK: Which day is meant

    /// The real day. Without a year it's the next one, or one just gone: in December, "Jan 7" is next year.
    static func date(_ d: Day, now: Date, calendar cal: Calendar = .current) -> Date? {
        let today = cal.startOfDay(for: now), parts = cal.dateComponents([.year, .month], from: today)
        func real(_ y: Int, _ m: Int) -> Date? {
            let c = DateComponents(year: y, month: m, day: d.day)
            guard let at = cal.date(from: c), cal.component(.day, from: at) == d.day else { return nil }
            return at
        }
        if let m = d.month {
            if let y = d.year { return real(y, m) }
            let justGone = today.addingTimeInterval(-60 * 86400)
            return (parts.year! - 1...parts.year! + 8).lazy.compactMap { real($0, m) }.first { $0 >= justGone }
        }
        return next(d.day, from: today, after: today, cal)
    }

    /// The first `day`th on or after `after`, looking from the month of `from`.
    private static func next(_ day: Int, from: Date, after: Date, _ cal: Calendar) -> Date? {
        let p = cal.dateComponents([.year, .month], from: from)
        return (0...12).lazy.compactMap { i -> Date? in
            guard let at = cal.date(from: DateComponents(year: p.year, month: p.month! + i, day: day)), cal.component(.day, from: at) == day else { return nil }
            return at
        }.first { $0 >= after }
    }

    // MARK: What a correction changed

    struct Change: Equatable {
        var from: Date
        var to: Date
        var oldTime: Clock?
        var newTime: Clock?
    }

    /// The date you corrected: old and new each hold exactly one, and they differ. Nil in every other case.
    static func change(from old: String, to new: String, now: Date, region: Region = .mac, calendar cal: Calendar = .current) -> Change? {
        let today = cal.startOfDay(for: now)
        let a = days(in: old, region: region), b = days(in: new, region: region)
        guard a.count == 1, b.count == 1, b[0].month != nil, let from = date(a[0], now: now, calendar: cal) else { return nil }
        var to = date(b[0], now: now, calendar: cal)
        if b[0].year == nil, let y = a[0].year {
            let same = date(Day(day: b[0].day, month: b[0].month, year: y, range: b[0].range, pieces: []), now: now, calendar: cal)
            if let same, same >= today { to = same }
        }
        guard let to, from != to, to >= today, b[0].year != nil || to.timeIntervalSince(today) < 300 * 86400 else { return nil }
        var c = Change(from: from, to: to)
        let t = times(in: old, region: region).map(\.clock), u = times(in: new, region: region).map(\.clock)
        if t.count == 1, u.count == 1, t != u { c.oldTime = t[0]; c.newTime = u[0] }
        return c
    }

    private static let repeating = #"\b(every|each|monthly|weekly|always|usually|gets? paid|paid on|pays?|rent|allowance|meets|meetings are|months?|(1st|2nd|3rd|[4-9]th)( and| or|,|/).*(st|nd|rd|th)\b)\b"#

    /// Notes are read weeks later, so "next Thursday" and "the 27th" are saved as the real date.
    /// Correcting "Jan 7" to "the 27th" stays in January. `sure` is false when "next Thursday" could mean two days.
    static func settled(_ text: String, was old: String? = nil, now: Date, region: Region = .mac, calendar cal: Calendar = .current) -> (text: String, sure: Bool) {
        let today = cal.startOfDay(for: now), s = text as NSString, whole = NSRange(location: 0, length: s.length)
        var edits: [(NSRange, Date)] = [], sure = true
        let oldDays = old.map { days(in: $0, region: region) } ?? []
        let near = oldDays.count == 1 ? date(oldDays[0], now: now, calendar: cal) : nil
        // "Rent is due on the 1st of every month" isn't one day.
        let repeats = text.range(of: repeating, options: [.regularExpression, .caseInsensitive]) != nil
        for d in days(in: text, region: region) where d.month == nil {
            if near == nil, repeats { continue }
            // "Monday the 1st" is the first 1st that's a Monday.
            if let w = d.pieces.first(where: { $0.piece == .weekday }).flatMap({ p in weekdays.firstIndex { $0.hasPrefix(s.substring(with: p.range).lowercased().prefix(3)) } }) {
                let fits = (0...3).lazy.compactMap { i -> Date? in
                    let p = cal.dateComponents([.year, .month], from: today)
                    guard let at = cal.date(from: DateComponents(year: p.year, month: p.month! + i, day: d.day)), cal.component(.day, from: at) == d.day, at >= today else { return nil }
                    return cal.component(.weekday, from: at) == w + 1 ? at : nil
                }.first
                if let fits { edits.append((d.range, fits)) } else { sure = false }
                continue
            }
            let month = near.flatMap { cal.dateInterval(of: .month, for: $0)?.start }
            guard let at = next(d.day, from: near ?? today, after: max(today, month ?? today), cal) else { continue }
            // Takes the "the" along: "on the 27th" → "on Jan 27".
            let the = s.range(of: "the ", options: [.caseInsensitive, .backwards, .anchored], range: NSRange(location: 0, length: d.range.location))
            edits.append((the.location == NSNotFound ? d.range : NSUnionRange(the, d.range), at))
        }
        let words = try! NSRegularExpression(pattern: #"\b(?:(?<which>next|this) (?<wd>(?:mon|tues|wednes|thurs|fri|satur|sun)day)|(?<near>today|tomorrow))\b(?!['’])"#, options: .caseInsensitive)
        for m in words.matches(in: text, range: whole) {
            func part(_ n: String) -> String? { let r = m.range(withName: n); return r.location == NSNotFound ? nil : s.substring(with: r).lowercased() }
            var ahead = part("near") == "tomorrow" ? 1 : 0
            if let wd = part("wd").flatMap({ weekdays.firstIndex(of: $0) }) {
                let now = cal.component(.weekday, from: today) - 1
                ahead = (wd - now + 7) % 7
                if part("which") == "next" {
                    // Still to come this week (Monday to Sunday): most people mean the week after, but not everybody.
                    if ahead > 0, (now + 6) % 7 < (wd + 6) % 7 { sure = false; ahead += 7 }
                    if ahead == 0 { ahead = 7 }
                }
            }
            // "next Thursday the 7th": the number says which one.
            if let i = edits.firstIndex(where: { NSIntersectionRange($0.0, m.range).length > 0 }) { edits[i].0 = NSUnionRange(edits[i].0, m.range); continue }
            if days(in: text, region: region).contains(where: { NSIntersectionRange($0.range, m.range).length > 0 }) { continue }
            if let at = cal.date(byAdding: .day, value: ahead, to: today) { edits.append((m.range, at)) }
        }
        let out = NSMutableString(string: text)
        for (r, at) in edits.sorted(by: { $0.0.location > $1.0.location }) {
            let p = cal.dateComponents([.month, .day], from: at), name = String(months[p.month! - 1].prefix(3)).capitalized
            let before = s.substring(to: r.location).lowercased().split(separator: " ").last.map(String.init)
            let on = before == "is" || before == "was" ? (s.substring(with: r).first?.isNumber == true ? "" : "on ") : ""
            out.replaceCharacters(in: r, with: on + (region.dayFirst ? "\(p.day!) \(name)" : "\(name) \(p.day!)"))
        }
        return (out as String, sure)
    }

    // MARK: Writing the new date in the old style

    static func rewrite(_ text: String, _ c: Change, now: Date, region: Region = .mac, calendar cal: Calendar = .current) -> String {
        let s = text as NSString
        var edits: [(NSRange, String)] = []
        let from = cal.dateComponents([.weekday], from: c.from), to = cal.dateComponents([.year, .month, .day, .weekday], from: c.to)
        func weekday(_ r: NSRange) {
            let old = s.substring(with: r), l = old.lowercased()
            guard weekdays[from.weekday! - 1].hasPrefix(l) else { return }
            edits.append((r, like(old, l.hasSuffix("day") ? weekdays[to.weekday! - 1] : String(weekdays[to.weekday! - 1].prefix(3)))))
        }
        if c.from != c.to {
            let all = days(in: text, region: region)
            for d in all where date(d, now: now, calendar: cal) == c.from {
                for (piece, r) in d.pieces {
                    let old = s.substring(with: r)
                    func number(_ n: Int) -> String { old.hasPrefix("0") && n < 10 ? "0\(n)" : "\(n)" }
                    switch piece {
                    case .weekday: weekday(r)
                    case .month:
                        let full = months[to.month! - 1]
                        edits.append((r, like(old, months.contains(old.lowercased()) ? full : String(full.prefix(3)))))
                    case .monthNumber: edits.append((r, number(to.month!)))
                    case .day: edits.append((r, number(to.day!)))
                    case .ordinal: edits.append((r, like(old, ordinal(to.day!))))
                    case .year: edits.append((r, old.count == 2 ? String(format: "%02d", to.year! % 100) : "\(to.year!)"))
                    }
                }
            }
            // "ACT on Thursday"
            let alone = try! NSRegularExpression(pattern: #"\bon ((?:mon|tues|wednes|thurs|fri|satur|sun)day)\b"#, options: .caseInsensitive)
            for m in alone.matches(in: text, range: NSRange(location: 0, length: s.length)) where !all.contains(where: { NSIntersectionRange($0.range, m.range).length > 0 }) {
                weekday(m.range(at: 1))
            }
        }
        if let old = c.oldTime, let new = c.newTime {
            for t in times(in: text, region: region) where t.clock == old { edits.append((t.range, time(new, like: s.substring(with: t.range)))) }
        }
        let out = NSMutableString(string: text)
        for (r, w) in edits.sorted(by: { $0.0.location > $1.0.location }) { out.replaceCharacters(in: r, with: w) }
        return out as String
    }

    private static func like(_ old: String, _ new: String) -> String {
        old == old.uppercased() ? new.uppercased() : old == old.lowercased() ? new.lowercased() : new.prefix(1).uppercased() + new.dropFirst()
    }

    private static func ordinal(_ n: Int) -> String {
        (11...13).contains(n) ? "th" : [1: "st", 2: "nd", 3: "rd"][n % 10] ?? "th"
    }

    private static func time(_ c: Clock, like old: String) -> String {
        let letters = old.filter(\.isLetter)
        if letters.isEmpty { return String(format: old.hasPrefix("0") ? "%02d:%02d" : "%d:%02d", c.hour, c.minute) }
        let named = letters.count > 2   // noon, midnight
        let h = c.hour % 12 == 0 ? 12 : c.hour % 12
        var half = c.hour < 12 ? "am" : "pm"
        if !named, old.contains(".") { half = c.hour < 12 ? "a.m." : "p.m." }
        if !named, letters == letters.uppercased() { half = half.uppercased() }
        return "\(h)" + (old.contains(":") || c.minute != 0 ? String(format: ":%02d", c.minute) : "") + (named || old.contains(" ") ? " " : "") + half
    }
}
