import EventKit

/// A reminder as plain values, so what to change can be decided (and tested) away from Apple Reminders.
struct MadeReminder: Equatable {
    let id: String
    var title: String
    var notes: String?
    var due: DateComponents?
    var done = false
    var repeats = false
}

struct ReminderMove: Equatable { let before: MadeReminder; let after: MadeReminder }

/// When you correct a date in the map, the reminders Tether made with the same mistake move too.
/// Only when it's clearly the same thing; otherwise nothing is touched. One match moves; for several, Tether asks.
enum ReminderFix {
    static func plan(_ all: [MadeReminder], change c: DateWords.Change, item: MemoryNode, note: String, people: [String], now: Date,
                     region: DateWords.Region = .mac, calendar cal: Calendar = .current) -> [ReminderMove] {
        all.compactMap { r in
            guard r.notes?.hasPrefix(ReminderEngine.madeNote) == true, !r.done, !r.repeats, var due = r.due, let at = cal.date(from: due),
                  due.hour == nil ? cal.startOfDay(for: at) >= cal.startOfDay(for: now) : at > now,
                  cal.isDate(at, inSameDayAs: c.from), isAbout(r.title, item: item, note: note, people: people) else { return nil }
            // Its title gives another date: not the same mistake.
            let written = DateWords.days(in: r.title, region: region)
            guard written.isEmpty || written.contains(where: { DateWords.date($0, now: now, calendar: cal) == c.from }) else { return nil }
            var change = c
            let to = cal.dateComponents([.year, .month, .day], from: c.to)
            due.year = to.year; due.month = to.month; due.day = to.day
            if let old = c.oldTime, let new = c.newTime, due.hour == old.hour, (due.minute ?? 0) == old.minute {
                due.hour = new.hour; due.minute = new.minute
            } else { change.oldTime = nil; change.newTime = nil }
            guard due != r.due, let then = cal.date(from: due), due.hour == nil || then > now else { return nil }
            var after = r
            after.due = due
            after.title = DateWords.rewrite(r.title, change, now: now, region: region, calendar: cal)
            // The first line is Tether's own mark.
            if let notes = r.notes, let line = notes.firstIndex(of: "\n") {
                after.notes = notes[..<line] + DateWords.rewrite(String(notes[line...]), change, now: now, region: region, calendar: cal)
            }
            return ReminderMove(before: r, after: after)
        }
    }

    /// What to write back, or nil if the reminder was changed or ticked off since.
    static func undone(_ m: ReminderMove, current: MadeReminder?) -> MadeReminder? { current == m.after ? m.before : nil }

    /// "Moved “Study for chemistry” from Jan 9 to Jan 12"
    static func words(_ moves: [ReminderMove], calendar cal: Calendar = .current) -> String {
        guard let m = moves.first, let a = m.before.due, let b = m.after.due, let from = cal.date(from: a), let to = cal.date(from: b) else { return "" }
        func day(_ d: Date) -> String { d.formatted(.dateTime.month(.abbreviated).day()) }
        let t = times(moves, cal)
        if t.count == moves.count, Set(t.map(\.time)).count == 1 { return "Moved " + titles(moves) + " from \(day(from)) to \(day(to)), \(t[0].time)" }
        return "Moved " + titles(moves) + " from \(day(from)) to \(day(to))" + newTimes(t)
    }

    /// The ones that also get another time.
    private static func times(_ moves: [ReminderMove], _ cal: Calendar) -> [(title: String, time: String)] {
        moves.compactMap { m in
            guard let a = m.before.due, let b = m.after.due, a.hour != b.hour || a.minute != b.minute, let to = cal.date(from: b) else { return nil }
            return (m.before.title, to.formatted(date: .omitted, time: .shortened))
        }
    }

    private static func newTimes(_ t: [(title: String, time: String)]) -> String {
        t.isEmpty ? "" : ". New time: " + t.map { "“\($0.title)” at \($0.time)" }.joined(separator: ", ")
    }

    static func question(_ moves: [ReminderMove], calendar cal: Calendar = .current) -> String {
        guard let to = moves.first?.after.due.flatMap({ cal.date(from: $0) }) else { return "" }
        return "Move these reminders to \(to.formatted(.dateTime.month(.abbreviated).day())) too? " + titles(moves) + newTimes(times(moves, cal))
    }

    private static func titles(_ moves: [ReminderMove]) -> String { moves.map { "“\($0.before.title)”" }.formatted(.list(type: .and)) }

    // MARK: Is it the same thing?

    /// Words that say what kind of thing it is. A chemistry test and chemistry homework aren't the same.
    private static let kinds: [String: String] = {
        let groups = ["test exam quiz midterm final finals", "homework hw worksheet assignment problems", "essay paper draft", "project", "lab", "report", "slides presentation",
                      "practice rehearsal training", "meeting meet call", "birthday bday", "party", "game match", "registration register signup", "appointment", "interview",
                      "concert show recital", "trip flight", "form application"]
        return Dictionary(uniqueKeysWithValues: groups.flatMap { g in g.split(separator: " ").map { (String($0), String(g.prefix { $0 != " " })) } })
    }()

    private static let small: Set<String> = ["the", "and", "for", "with", "from", "that", "this", "about", "are", "was", "will", "has", "have", "due", "not", "its", "his", "her",
                                             "their", "your", "starts", "ends", "date", "noon", "midnight", "until", "before", "after"]

    private static func said(_ s: String) -> [String] {
        MemoryGate.tokens(s.replacingOccurrences(of: #"['’]s\b"#, with: "", options: .regularExpression))
    }

    private static func like(_ a: String, _ b: String) -> Bool {
        a == b || (min(a.count, b.count) >= 4 && (a.hasPrefix(b) || b.hasPrefix(a))) || (min(a.count, b.count) >= 5 && a.prefix(5) == b.prefix(5))
    }

    /// "chem" is chemistry, but "physical" isn't physics and "bandages" aren't the band.
    private static func isItem(_ word: String, _ core: String) -> Bool {
        word == core || word == core + "s" || word == core + "es" || word + "s" == core || (word.count >= 4 && core.hasPrefix(word)) || (core.count >= 6 && word.hasPrefix(core))
    }

    static func isAbout(_ title: String, item: MemoryNode, note: String, people: [String]) -> Bool {
        let t = said(title), known = Set(said(note) + said(item.name))
        // Somebody else is in it: maybe their thing, not yours.
        let owners = title.matches(of: #/(\p{L}+)['’]s\b/#).map { String($0.1).lowercased() }.filter { !["let", "it", "that", "what", "here"].contains($0) }
        let others = people.compactMap { said($0).first }.filter { $0.count > 2 } + owners
        guard !others.contains(where: { t.contains($0) && !known.contains($0) }) else { return false }
        let mine = Set(known.compactMap { kinds[$0] }), theirs = Set(t.compactMap { kinds[$0] })
        guard mine.isEmpty || theirs.isEmpty || !mine.isDisjoint(with: theirs) else { return false }

        let core = said(item.name).filter { item.category == .person || MemoryGate.core(item.name).contains($0) }
        guard let first = core.first else { return false }
        // "ACT" isn't the "act" in "Act on the feedback".
        let capitals = item.name.split { !$0.isLetter }.filter { $0.count > 1 && $0 == $0.uppercased() }.map(String.init)
        guard capitals.allSatisfy({ c in title.split { !$0.isLetter }.contains { $0 == c } }) else { return false }
        guard item.category == .person else { return core.allSatisfy { c in t.contains { isItem($0, c) } } }
        // Everything with Maya isn't Maya's birthday: another word has to match too.
        var plain = note as NSString
        for r in (DateWords.days(in: note).map(\.range) + DateWords.times(in: note).map(\.range)).sorted(by: { $0.location > $1.location }) where NSMaxRange(r) <= plain.length {
            plain = plain.replacingCharacters(in: r, with: " ") as NSString
        }
        let rest = Set(said(plain as String).filter { $0.count > 2 && !small.contains($0) }).subtracting(said(item.name))
        return t.contains(first) && (!mine.isDisjoint(with: theirs) || rest.contains { w in t.contains { like($0, w) } })
    }
}

// MARK: - Apple Reminders

extension MadeReminder {
    init(_ r: EKReminder) {
        let d = r.dueDateComponents.map { DateComponents(year: $0.year, month: $0.month, day: $0.day, hour: $0.hour, minute: $0.minute) }
        self.init(id: r.calendarItemIdentifier, title: r.title ?? "", notes: r.notes, due: d, done: r.isCompleted, repeats: r.hasRecurrenceRules)
    }
}

extension ReminderEngine {
    /// The reminders Tether made with the mistake you just corrected, and what they should become. Changes nothing.
    func movesFor(_ c: DateWords.Change, item: MemoryNode, note: String, people: [String]) async -> [ReminderMove] {
        guard !AppModel.isTest, hasReminderAccess else { return [] }
        let found: [MadeReminder] = await withCheckedContinuation { done in
            store.fetchReminders(matching: store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)) { r in
                done.resume(returning: (r ?? []).map(MadeReminder.init))
            }
        }
        return ReminderFix.plan(found, change: c, item: item, note: note, people: people, now: Date())
    }

    /// Returns the ones that really moved.
    func move(_ moves: [ReminderMove]) -> [ReminderMove] {
        guard !AppModel.isTest, hasReminderAccess else { return [] }
        let done = moves.filter { write($0.after, over: $0.before) }
        if !done.isEmpty { model?.notifier.refresh() }
        return done
    }

    /// Puts them back, except ones changed since. Returns the ones that went back.
    func putBack(_ moves: [ReminderMove]) -> [ReminderMove] {
        guard !AppModel.isTest, hasReminderAccess else { return [] }
        let back = moves.filter { m in
            let now = (store.calendarItem(withIdentifier: m.after.id) as? EKReminder).map(MadeReminder.init)
            return ReminderFix.undone(m, current: now).map { write($0, over: m.after) } ?? false
        }
        if !back.isEmpty { model?.notifier.refresh() }
        return back
    }

    private func write(_ want: MadeReminder, over old: MadeReminder) -> Bool {
        guard let r = store.calendarItem(withIdentifier: want.id) as? EKReminder, MadeReminder(r) == old, r.calendar?.allowsContentModifications == true,
              var due = r.dueDateComponents, let new = want.due, let from = old.due.flatMap({ Calendar.current.date(from: $0) }), let to = Calendar.current.date(from: new) else { return false }
        due.year = new.year; due.month = new.month; due.day = new.day; due.hour = new.hour; due.minute = new.minute; due.weekday = nil
        r.title = want.title; r.notes = want.notes; r.dueDateComponents = due
        // Its alerts move along by the same amount.
        r.alarms = r.alarms?.map { a in a.absoluteDate.map { EKAlarm(absoluteDate: $0.addingTimeInterval(to.timeIntervalSince(from))) } ?? a }
        do { try store.save(r, commit: true); return true } catch {
            r.reset()
            model?.event("Couldn't change “\(old.title)”: \(error.localizedDescription)")
            return false
        }
    }
}
