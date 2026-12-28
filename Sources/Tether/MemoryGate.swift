import Foundation

/// The rules for what may enter the second brain. The on-device model suggests far too much (apps, window
/// titles, single words, one-off homework), so code has the last word here.
enum MemoryGate {
    /// How much has to be seen before something shows on the map: on different days, not just often in one evening.
    static let daysNeeded = 2
    static let sightingsNeeded = 3
    /// Something seen once and never again is dropped after this long.
    static let candidateLife: TimeInterval = 14 * 86400

    // MARK: Names

    /// Apps and websites everyone uses. They say what you have open, not who you are.
    static let everydayApps: Set<String> = [
        "safari", "chrome", "google chrome", "firefox", "arc", "brave", "edge", "messages", "imessage", "mail", "gmail", "facetime",
        "calendar", "google calendar", "notes", "reminders", "finder", "terminal", "iterm", "photos", "preview", "maps", "music",
        "apple music", "spotify", "settings", "system settings", "passwords", "app store", "xcode", "vs code", "visual studio code",
        "cursor", "unity hub", "iphone mirroring", "usernotificationcenter", "notification center", "quicktime player", "textedit",
        "chatgpt", "claude", "claude code", "codex", "gemini", "copilot", "perplexity", "google", "google drive", "drive",
        "google docs", "google slides", "google sheets", "google classroom", "docs", "slides", "sheets", "word", "excel",
        "powerpoint", "outlook", "onedrive", "notion", "canva", "figma", "slack", "zoom", "teams", "discord", "whatsapp", "telegram",
        "signal", "instagram", "snapchat", "tiktok", "twitter", "x", "facebook", "reddit", "pinterest", "linkedin", "youtube",
        "netflix", "hulu", "twitch", "amazon", "ebay", "schoology", "canvas", "wayground", "quizizz", "kahoot", "quizlet",
        "ap classroom", "khan academy", "college board", "genesis", "github", "gitlab", "supabase", "cloudflare", "vercel", "netlify",
        "fly.io", "squarespace", "wix", "saashub", "stack overflow", "wikipedia", "macos", "ios", "windows", "iphone", "ipad", "mac",
        "macbook", "app lab", "qr code generator", "cura", "ultimaker cura", "bambu studio", "prusaslicer", "onshape", "fusion 360", "blender",
    ]

    /// Words that name a kind of thing, not a thing.
    static let genericWords: Set<String> = [
        "app", "apps", "application", "website", "site", "page", "web", "online", "software", "tool", "tools", "code", "file", "files",
        "folder", "document", "doc", "docs", "draft", "drafts", "preview", "login", "dashboard", "settings", "test", "tests", "testing",
        "exam", "exams", "quiz", "quizzes", "homework", "worksheet", "worksheets", "packet", "practice", "prep", "preparation", "review",
        "study", "studying", "guide", "notes", "unit", "chapter", "lesson", "activity", "check", "assignment", "assignments", "class",
        "classes", "school", "course", "project", "projects", "task", "tasks", "work", "goal", "goals", "hobby", "hobbies", "interest",
        "interests", "habit", "habits", "person", "people", "friend", "friends", "family", "mom", "dad", "group", "chat", "team",
        "meeting", "event", "events", "game", "games", "gaming", "video", "videos", "music", "movie", "movies", "user", "me", "you",
        "self", "student", "teacher", "tomorrow", "today", "tonight", "yesterday", "week", "weekend", "fix", "fixes", "plan", "plans",
        "list", "advice", "answer", "answers", "questions", "results", "resources", "template", "templates", "related", "progress",
        "mastery", "session", "locate", "resume", "the", "a", "an", "of", "for", "and", "to", "in", "on", "my", "with", "new", "cards",
        "development", "production", "computer", "phone", "screen", "text", "message", "outreach", "upgrades", "features", "feature",
        "none", "unknown", "nothing", "other", "general", "various", "intro", "mac", "ios", "honors", "cp", "ap",
    ]

    static func tokens(_ s: String) -> [String] {
        s.lowercased().replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "'", with: "")
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// The words that make a name what it is: "Garden website fixes" → [garden].
    static func core(_ name: String) -> [String] {
        tokens(name).filter { !genericWords.contains($0) && !($0.count == 4 && Int($0) != nil) }
    }

    /// Why this can't go in the brain, or nil if the name is fine. `me` is the user's own name.
    static func problem(withName raw: String, category: MemoryCategory, me: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = name.lowercased(), t = tokens(name), key = core(name)
        guard (2...40).contains(name.count), (1...5).contains(t.count) else { return "not a name" }
        if everydayApps.contains(lower) { return "just an app or website" }
        if key.isEmpty || t.contains("related") { return "too general" }
        if lower.range(of: #"https?:|www\.|/|\|| — |, |\.(com|org|net|io|dev|ai|edu|gov|app|swift|pdf|docx?|png|jpe?g|3mf|stl|zip|html|js|py|txt)\b"#,
                       options: .regularExpression) != nil { return "a file or web address" }
        // DriftShieldConfigurationExtension: code, not a thing in your life.
        if t.count == 1, name.count > 18 { return "a file or code name" }
        if lower.range(of: #"\b\d+\.\d+\b|\bunit \d|\bchapter \d|\bactivity \d|\blesson \d"#, options: .regularExpression) != nil { return "one assignment" }
        let mine = Set(tokens(me))
        if !mine.isEmpty, t.contains(where: mine.contains), Set(t).isSubset(of: mine) || category == .person && mine.contains(t[0]) { return "that's you" }
        if category == .person {
            let titles: Set<String> = ["mr", "mrs", "ms", "dr", "coach"]
            let words = name.split(separator: " ")
            guard (1...3).contains(words.count), words.allSatisfy({ $0.first?.isUppercase == true && $0.allSatisfy { $0.isLetter || "'’-.".contains($0) } }),
                  t.contains(where: { !titles.contains($0) && $0.count >= 3 }) else { return "not a person's name" }
        }
        return nil
    }

    /// The same thing under another name: "Precalc", "AP Precalculus" and "Precalc practice" are one class.
    static func same(_ a: String, _ b: String) -> Bool {
        let x = core(a), y = core(b)
        guard !x.isEmpty, x.count == y.count else { return false }
        return zip(x.sorted(), y.sorted()).allSatisfy { p, q in
            p == q || (min(p.count, q.count) >= 5 && (p.hasPrefix(q) || q.hasPrefix(p)))
        }
    }

    /// One person: "Noah" and "Noah Example". Two people who share a first name but have different last names are not.
    static func samePerson(_ a: String, _ b: String) -> Bool {
        let x = tokens(a), y = tokens(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        return x == y || (x.count < y.count ? Array(y.prefix(x.count)) == x : Array(x.prefix(y.count)) == y)
    }

    /// The apps in what Tether just saw ("Screen of Blender — …"): being open doesn't make an app part of your life.
    /// Projects are left alone, since something you build is also an app you open.
    static func isOpenApp(_ name: String, category: MemoryCategory, in seen: String) -> Bool {
        guard category != .project, category != .person else { return false }
        return seen.split(separator: "\n").contains { line in
            guard let r = line.range(of: "Screen of ") ?? line.range(of: "Chat on screen in ") else { return false }
            let app = line[r.upperBound...].components(separatedBy: " — ")[0].trimmingCharacters(in: CharacterSet(charactersIn: ": "))
            return tokens(app) == tokens(name)
        }
    }

    // MARK: Facts

    /// Things you did once, or anyone could say. A fact has to still be true next month.
    static let passing = #"^(is |are |was |were |has |have )?(been )?(currently |often |also |recently |repeatedly |must |should )?(us(es?|ed|ing)|check(s|ed|ing)?|open(s|ed|ing)?|view(s|ed|ing)?|visit(s|ed|ing)?|look(s|ed|ing)?|search(es|ed|ing)?|review(s|ed|ing)?|read(s|ing)?|discuss(es|ed|ing)?|talk(s|ed|ing)?|convers(es?|ed|ing)|chat(s|ted|ting)?|ask(s|ed|ing)?|receiv(es?|ed|ing)|mention(s|ed|ing)?|shar(es?|ed|ing)|agree(s|d|ing)?|confirm(s|ed|ing)?|send(s|ing)?|sent|repl(y|ies|ied)|access(es|ed|ing)?|brows(es?|ed|ing)|interact(s|ed|ing)?|engag(es?|ed|ing)|click(s|ed|ing)?|navigat(es?|ed|ing)|creat(es?|ed|ing)|explain(s|ed|ing)?|explor(es?|ed|ing)|invit(es?|ed|ing)|test(s|ed|ing)?|troubleshoot(s|ing)?|clos(es?|ed|ing)|set(s|ting)? up|ran|runs?|running|wait(s|ed|ing)?|connected|related|associated|needs?|plans? to|wants? to)\b|\busing\b|^was \w+ing\b"#
    static let dated = #"\b(today|tonight|tomorrow|yesterday|tmr|right now|this (morning|afternoon|evening|week|weekend)|next (week|month)|due|(mon|tues|wednes|thurs|fri|satur|sun)day|\d{1,2}(:\d\d)? ?(am|pm)|at \d{1,2})\b"#

    private static let filler: Set<String> = ["the", "and", "for", "with", "user", "users", "their", "they", "has", "have", "who", "that", "this", "from",
                                              "about", "being", "are", "was", "his", "her", "him", "she", "its", "into", "some", "something"]

    /// "Me is on the team" → "Is on the team".
    static func tidied(_ fact: String) -> String {
        let t = fact.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: #"^(the user|user|me|you) "#, with: "", options: [.regularExpression, .caseInsensitive])
        return t.prefix(1).uppercased() + t.dropFirst()
    }

    static func problem(withFact fact: String, about name: String, source: String?) -> String? {
        var f = ReminderEngine.plain(tidied(fact))
        // "Maya mentioned…" is as much a passing moment as "mentioned…".
        for lead in [name.lowercased(), name.lowercased().split(separator: " ").first.map(String.init) ?? name.lowercased()] where f.hasPrefix(lead + " ") {
            f = String(f.dropFirst(lead.count + 1))
        }
        let words = ReminderEngine.words(fact)
        guard fact.count >= 12, fact.count <= 140, words.count >= 3 else { return "too thin" }
        if MemoryEngine.looksSensitive(fact) { return "private" }
        if f.range(of: passing, options: .regularExpression) != nil { return "a passing moment" }
        if f.range(of: dated, options: .regularExpression) != nil { return "only true for a day" }
        // What it adds beyond the name has to come from what was really on screen or said.
        let said = words.subtracting(tokens(name)).subtracting(filler)
        guard !said.isEmpty else { return "says nothing" }
        if let source {
            let seen = ReminderEngine.words(source)
            let found = said.filter { w in seen.contains { $0.prefix(5) == w.prefix(5) } }
            if found.count * 2 < said.count { return "not what was seen" }
        }
        return nil
    }

    /// Your corrections win: true for a note you corrected or deleted, and for a date other than the one you gave.
    static func corrected(_ fact: String, about node: MemoryNode, known: [String: MemoryNode], removed: [RemovedNote], region: DateWords.Region = .mac) -> Bool {
        // The same mistake can come in through something else: "Study plan: ACT is on Jan 7".
        func involved(_ key: String, _ names: [String]) -> Bool {
            key == node.key || names.contains { n in MemoryEngine.appears(n, in: fact) || node.names.contains { same($0, n) } }
        }
        let gone = removed.filter { involved($0.key, $0.names) }
        let mine = ([node] + known.values.filter { $0.key != node.key && $0.mine != nil && involved($0.key, $0.names) })
            .flatMap { n in (n.mine ?? []).map { (note: $0, names: n.names) } }
        let days = DateWords.days(in: fact, region: region)
        if gone.contains(where: { sameNote($0.text, fact, names: $0.names + node.names) }) { return true }
        let old = gone.flatMap { DateWords.days(in: $0.text, region: region) }
        // A dated note of yours only rules out other dates for the same thing: your quiz says nothing about the final.
        let right = mine.filter { sameEvent($0.note, fact, names: $0.names + node.names, region: region) }.flatMap { DateWords.days(in: $0.note, region: region) }
        return days.contains { d in !right.contains { $0.fits(d) } && (!right.isEmpty || old.contains { $0.fits(d) }) }
    }

    /// Whether two notes with a date in them are about the same thing. One that only gives the date is about the item itself.
    static func sameEvent(_ a: String, _ b: String, names: [String], region: DateWords.Region) -> Bool {
        func key(_ t: String) -> Set<String> {
            var s = t as NSString
            for r in (DateWords.days(in: t, region: region).map(\.range) + DateWords.times(in: t, region: region).map(\.range)).sorted(by: { $0.location > $1.location }) where NSMaxRange(r) <= s.length {
                s = s.replacingCharacters(in: r, with: " ") as NSString
            }
            let plain = ["is", "a", "an", "of", "in", "on", "at", "to", "by", "me", "my", "will", "be", "takes", "take", "taking", "place", "date", "day", "exam", "test", "happens", "scheduled", "held", "starts", "am", "pm", "not"]
            return Set(tokens(s as String).filter { $0.first?.isNumber != true }).subtracting(names.flatMap(tokens)).subtracting(filler).subtracting(plain)
        }
        let x = Set(key(a).map(stem)), y = Set(key(b).map(stem))
        return x.isEmpty || y.isEmpty || !x.isDisjoint(with: y)
    }

    /// "plays", "playing" and "player" are one word here; "Thursdays" and "Tuesdays" aren't.
    static func stem(_ w: String) -> String {
        for end in ["ings", "ing", "als", "al", "ers", "er", "ed", "es", "s", "e"] where w.hasSuffix(end) && w.count - end.count >= 3 { return String(w.dropLast(end.count)) }
        return w
    }

    private static let nots: Set<String> = ["no", "not", "never", "longer", "stopped", "quit", "isn", "doesn", "don", "won"]

    /// The same note in slightly other words. Another number or another key word makes it a different one.
    static func sameNote(_ a: String, _ b: String, names: [String]) -> Bool {
        if a.lowercased() == b.lowercased() { return true }
        let skip = Set(names.flatMap(tokens)).union(filler).union(["is", "a", "an", "of", "in", "on", "at", "to", "by", "me", "my"])
        let p = Set(tokens(a)), q = Set(tokens(b))
        guard p.isDisjoint(with: nots) == q.isDisjoint(with: nots) else { return false }   // "no longer plays" is the opposite
        let x = Set(p.subtracting(skip).map(stem)), y = Set(q.subtracting(skip).map(stem))
        func numbers(_ s: Set<String>) -> Set<String> { s.filter { $0.first?.isNumber == true } }
        guard !x.isEmpty, !y.isEmpty, numbers(x) == numbers(y) else { return false }
        // One extra word is still the same note, unless there was hardly anything in it.
        return (x.isSubset(of: y) || y.isSubset(of: x)) && abs(x.count - y.count) <= max(1, min(x.count, y.count) - 1) && (x.count == y.count || min(x.count, y.count) >= 2)
    }

    // MARK: Proof

    /// Whether something has earned its place on the map.
    static func proven(_ n: MemoryNode) -> Bool {
        if n.byUser == true { return true }
        let days = n.days?.count ?? 1
        guard days >= daysNeeded, n.mentions >= sightingsNeeded else { return false }
        // Without a single real fact it takes a week's worth of days, and it can't be a tool.
        return !n.facts.isEmpty || (days >= 5 && n.category != .tool)
    }
}
