import Foundation

/// What Tether knows about a newer version, and when it may bring it up. No Sparkle and no clock in here, so it can be tested.
struct UpdateState: Codable, Equatable {
    struct Found: Codable, Equatable {
        var version: String
        /// CFBundleVersion, the number that decides what is newer.
        var build: String
        /// One short line of what's new, if the release notes have one.
        var news: String?
    }

    private(set) var found: Found?
    /// Not again before this.
    private(set) var askAfter: Date?
    static let pause: TimeInterval = 86400

    /// A check found this. An even newer version doesn't cut "Later" short.
    mutating func found(_ f: Found) { found = f }
    /// The bar or Sparkle's window was up, whatever was pressed: leave it for a day.
    mutating func asked(now: Date) { askAfter = now.addingTimeInterval(Self.pause) }
    /// Skipped in Sparkle's window, or a check says there's nothing newer.
    mutating func nothing() { found = nil }
    /// Tether opened: this build is that version or newer, so it's done.
    mutating func opened(build: String) {
        if let f = found, build.compare(f.build, options: .numeric) != .orderedAscending { self = UpdateState() }
    }

    /// `quiet`: a break, the tutorial, a call, nobody there. Nothing is lost; it's due as soon as that's over.
    func shouldAsk(now: Date, quiet: Bool) -> Bool {
        guard found != nil, !quiet else { return false }
        // Further away than a day means the Mac's clock was changed.
        return askAfter.map { now >= $0 || $0.timeIntervalSince(now) > Self.pause } ?? true
    }

    /// Checks also happen when Tether opens, unless there was one in the last hours. Sparkle does the daily ones itself.
    static func checkOnOpening(last: Date?, now: Date) -> Bool {
        last.map { now.timeIntervalSince($0) > 4 * 3600 } ?? false   // never checked: Sparkle does it right away
    }

    /// The first point of the release notes as a few plain words, or nothing if it isn't short.
    static func news(from html: String?) -> String? {
        guard let html, let item = html.range(of: "<li>", options: .caseInsensitive) else { return nil }
        var s = String(html[item.upperBound...])
        if let end = s.range(of: "</li>", options: .caseInsensitive) { s = String(s[..<end.lowerBound]) }
        s = s.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
        for (code, sign) in [("&quot;", "\""), ("&#39;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&")] { s = s.replacingOccurrences(of: code, with: sign) }
        s = s.components(separatedBy: .whitespacesAndNewlines.union(.controlCharacters)).filter { !$0.isEmpty }.joined(separator: " ")
        if let stop = s.range(of: "[.:!?]( |$)", options: .regularExpression) { s = String(s[..<stop.lowerBound]) }
        return (3...70).contains(s.count) ? s : nil
    }
}
