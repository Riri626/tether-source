import SwiftUI

/// One stretch of your day: what you were on, from when to when.
struct DayBlock: Codable, Equatable {
    var name: String
    /// Which document or page it was, so fixing a name fixes the time already spent on it.
    var key: String
    var rest = false
    var start: Date
    var end: Date
    var seconds: TimeInterval { end.timeIntervalSince(start) }
}

/// What you did today, for “Your day”. Only today is kept.
struct DayLog: Codable, Equatable {
    var day = ""
    var blocks: [DayBlock] = []

    static let breakName = "Break"
    /// A pause this short (a glance at something else) doesn't split a stretch in two.
    static let joins: TimeInterval = 40

    /// `seconds` more of something, ending now.
    mutating func add(_ name: String, key: String, rest: Bool = false, seconds: TimeInterval, now: Date) {
        let today = AppModel.dayKey(now)
        if day != today { day = today; blocks = [] }
        if let last = blocks.last, last.name == name, last.key == key, last.rest == rest, now >= last.end, now.timeIntervalSince(last.end) <= seconds + Self.joins {
            blocks[blocks.count - 1].end = now
            return
        }
        // Never before the last stretch ended, or before midnight.
        let start = max(now.addingTimeInterval(-seconds), blocks.last?.end ?? .distantPast, Calendar.current.startOfDay(for: now))
        guard start < now else { return }
        blocks.append(DayBlock(name: name, key: key, rest: rest, start: start, end: now))
    }

    mutating func rename(key: String, to name: String) {
        for i in blocks.indices where blocks[i].key == key && !blocks[i].rest { blocks[i].name = name }
    }

    /// Time that turned out to be work after all, put where nothing else was yet. Returns how much that was.
    mutating func fill(_ name: String, key: String, from: Date, to: Date) -> TimeInterval {
        let today = AppModel.dayKey(to)
        guard today == AppModel.dayKey() else { return 0 }   // before midnight: that day is gone
        if day != today { day = today; blocks = [] }
        var at = max(from, Calendar.current.startOfDay(for: to)), new: [DayBlock] = []
        for b in blocks where b.end > at && b.start < to {
            if b.start > at { new.append(DayBlock(name: name, key: key, start: at, end: b.start)) }
            at = b.end
        }
        if at < to { new.append(DayBlock(name: name, key: key, start: at, end: to)) }
        blocks = (blocks + new).sorted { $0.start < $1.start }
        return new.reduce(0) { $0 + $1.seconds }
    }

    /// One page's time as it was in `old`. Returns how much went away.
    mutating func putBack(key: String, from old: DayLog) -> TimeInterval {
        func its(_ l: DayLog) -> [DayBlock] { l.day == day ? l.blocks.filter { $0.key == key && !$0.rest } : [] }
        let now = its(self), before = its(old)
        blocks = (blocks.filter { $0.key != key || $0.rest } + before).sorted { $0.start < $1.start }
        return now.reduce(0) { $0 + $1.seconds } - before.reduce(0) { $0 + $1.seconds }
    }

    struct Lane: Identifiable, Equatable {
        let name: String
        let rest: Bool
        let seconds: TimeInterval
        let blocks: [DayBlock]
        var id: String { rest ? "rest" : name }
    }

    /// The things you spent most time on, then your breaks.
    func lanes(most: Int = 4) -> [Lane] {
        func lane(_ name: String, _ rest: Bool, _ b: [DayBlock]) -> Lane { Lane(name: name, rest: rest, seconds: b.reduce(0) { $0 + $1.seconds }, blocks: b) }
        let work = Dictionary(grouping: blocks.filter { !$0.rest }) { $0.name }.map { lane($0.key, false, $0.value) }
            .filter { $0.seconds >= 60 }.sorted { ($0.seconds, $1.name) > ($1.seconds, $0.name) }
        let rest = blocks.filter(\.rest)
        return Array(work.prefix(most)) + (rest.isEmpty ? [] : [lane(Self.breakName, true, rest)])
    }

    /// From the full hour before you began to now, never less than an hour.
    func span(now: Date) -> (start: Date, end: Date)? {
        guard let first = blocks.first?.start else { return nil }
        let hour = Calendar.current.dateInterval(of: .hour, for: first)?.start ?? first
        return (hour, max(now, blocks.last?.end ?? now, hour.addingTimeInterval(3600)))
    }

    /// Full hours to write under the lanes, at most five.
    func hours(now: Date) -> [Date] {
        guard let s = span(now: now) else { return [] }
        let all = stride(from: 0, through: s.end.timeIntervalSince(s.start), by: 3600).map { s.start.addingTimeInterval($0) }
        let step = max(1, Int((Double(all.count) / 5).rounded(.up)))
        return all.enumerated().filter { $0.offset % step == 0 }.map(\.element)
    }

    /// Names used today, newest first, for “Not right?”.
    func names(except: String?) -> [String] {
        var out: [String] = []
        for b in blocks.reversed() where !b.rest && b.name.lowercased() != except?.lowercased() && !b.name.lowercased().hasPrefix("your ") && !out.contains(where: { $0.lowercased() == b.name.lowercased() }) { out.append(b.name) }
        return out
    }

    /// "1 h 10 min", "35 min".
    static func spoken(_ s: TimeInterval) -> String {
        let m = Int(s / 60)
        return m < 60 ? "\(m) min" : m % 60 == 0 ? "\(m / 60) h" : "\(m / 60) h \(m % 60) min"
    }
}

/// Keeps today's log in a file only you can open. Yesterday's is overwritten.
@MainActor
final class DayBook: ObservableObject {
    @Published private(set) var log: DayLog
    private let file: URL?

    init(file: URL?) {
        self.file = file
        let saved = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(DayLog.self, from: $0) }
        log = saved?.day == AppModel.dayKey() ? saved! : DayLog()
    }

    static var usual: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Tether")
        OnlyYou.folder(dir)
        return dir.appending(path: "today.json")
    }

    func add(_ name: String, key: String, rest: Bool = false, seconds: TimeInterval, now: Date = Date()) {
        log.add(name, key: key, rest: rest, seconds: seconds, now: now); save()
    }

    func rename(key: String, to name: String) { log.rename(key: key, to: name); save() }

    func fill(_ name: String, key: String, from: Date, to: Date) -> TimeInterval { let s = log.fill(name, key: key, from: from, to: to); save(); return s }
    func putBack(key: String, from old: DayLog) -> TimeInterval { let s = log.putBack(key: key, from: old); save(); return s }

    /// Midnight passed with nothing to add yet.
    func newDay() { if log.day != AppModel.dayKey(), !log.blocks.isEmpty { log = DayLog(); save() } }

    private func save() {
        guard let file, let data = try? JSONEncoder().encode(log) else { return }
        try? data.write(to: file, options: .atomic)
        OnlyYou.file(file)
    }

    func pretend(_ l: DayLog) { log = l }
}

// MARK: - Names you corrected

/// A document you told Tether the right name of.
struct NamedDoc: Codable, Identifiable, Equatable {
    let key: String
    var name: String
    /// The app or site it's in, for the list in Settings.
    var place: String
    var at: Date
    var id: String { key }
}

@MainActor
final class DocNames: ObservableObject {
    static let shared = DocNames(store: AppModel.isTest ? nil : .standard)
    @Published private(set) var list: [NamedDoc]
    private let store: UserDefaults?

    init(store: UserDefaults?) {
        self.store = store
        list = store?.data(forKey: "documentNames").flatMap { try? JSONDecoder().decode([NamedDoc].self, from: $0) }?.filter { !$0.key.hasSuffix("/d/e") } ?? []
    }

    func name(for snap: ActivitySnapshot) -> String? {
        guard !list.isEmpty, let k = Self.key(snap) else { return nil }
        return list.first { $0.key == k }?.name
    }

    /// False if there's nothing to tell this document by later, so the name is only for now.
    @discardableResult
    func set(_ name: String, for snap: ActivitySnapshot) -> Bool {
        guard let k = Self.key(snap) else { return false }
        list.removeAll { $0.key == k }
        list.insert(NamedDoc(key: k, name: name, place: Place.host(snap.url.flatMap(URL.init(string:))) ?? snap.appName, at: Date()), at: 0)
        list = Array(list.prefix(200))
        save()
        return true
    }

    func remove(_ d: NamedDoc) { list.removeAll { $0.key == d.key }; save() }

    private func save() { if let store, let data = try? JSONEncoder().encode(list) { store.set(data, forKey: "documentNames") } }

    /// What stays the same about a document: its address, or else its own name in its app.
    /// Nil when there is nothing (a new, unnamed file; a window without a title), or it would rename other things too.
    nonisolated static func key(_ snap: ActivitySnapshot) -> String? {
        if let id = documentAddress(snap.url) { return id }
        if WorkName.kind(snap) != nil {
            return WorkName.documentName(snap.windowTitle, app: snap.appName).map { (snap.bundleID ?? snap.appName) + "|" + $0 }
        }
        guard let t = ContextDetection.normalize(snap.windowTitle), t.lowercased() != snap.appName.lowercased(),
              t.lowercased().range(of: #"^(untitled|new tab|start page|home|new chat|new session)\b"#, options: .regularExpression) == nil else { return nil }
        return snap.contextKey
    }

    /// "docs.google.com/document/d/abc/edit?x" → "docs.google.com/document/d/abc". Only for sites whose address names one document.
    nonisolated static func documentAddress(_ url: String?) -> String? {
        guard let u = url.flatMap(URL.init(string:)), let host = u.host()?.lowercased() else { return nil }
        let p = u.path().split(separator: "/").map(String.init)
        func upTo(_ n: Int) -> String { ([host] + p.prefix(n)).joined(separator: "/") }
        if host == "docs.google.com", let d = p.firstIndex(of: "d"), p.count > d + 1 {
            // Shared forms and published pages: /forms/d/e/<its id>/viewform
            if p[d + 1] == "e" { return p.count > d + 2 ? "docs.google.com/\(p[max(0, d - 1)])/d/e/\(p[d + 2])" : nil }
            return "docs.google.com/\(p[max(0, d - 1)])/d/\(p[d + 1])"
        }
        if host.hasSuffix("overleaf.com"), p.first == "project", p.count > 1 { return upTo(2) }
        if host.hasSuffix("canva.com"), p.first == "design", p.count > 1 { return upTo(2) }
        if host == "notion.so" || host.hasSuffix(".notion.so"), let last = p.last { return "notion.so/" + (last.split(separator: "-").last.map(String.init) ?? last) }
        return nil
    }
}

// MARK: - Pages that belong to a task

/// A page or document you said is for a task, on a nudge.
struct PageLink: Codable, Identifiable, Equatable {
    let key: String
    /// Its own name, and the app or site it's in, for the list in Settings.
    var page: String
    var place: String
    /// It can be for more than one; the newest comes first.
    var tasks: [String]
    var at: Date
    var id: String { key }
}

/// Kept apart from names you corrected: a link says what a page is for, not what it's called, and it counts only while you're on that task.
@MainActor
final class PageLinks: ObservableObject {
    static let shared = PageLinks(store: AppModel.isTest ? nil : .standard)
    @Published private(set) var list: [PageLink]
    /// Pages you said were work before 0.1.6, for any task: its key, and where it is.
    @Published private(set) var allowed: [String: String]
    /// Links for places that are more than one thing. Until you're away.
    private var now: [String: [String]] = [:]
    private let store: UserDefaults?

    init(store: UserDefaults?) {
        self.store = store
        list = store?.data(forKey: "pageLinks").flatMap { try? JSONDecoder().decode([PageLink].self, from: $0) }?.filter { !$0.key.hasSuffix("/d/e") } ?? []
        allowed = store?.dictionary(forKey: "userAllowedKeys") as? [String: String] ?? [:]
    }

    /// What it's remembered by; nil if it can't be, so a link is only for now.
    static func key(_ page: ActivitySnapshot) -> String? { isGeneral(page) ? nil : DocNames.key(page) }

    nonisolated static func place(_ page: ActivitySnapshot) -> String { Place.host(page.url.flatMap(URL.init(string:))) ?? page.appName }

    func tasks(for page: ActivitySnapshot) -> [String] {
        if let k = Self.key(page) { return list.first { $0.key == k }?.tasks ?? [] }
        return now[page.contextKey] ?? []
    }

    /// Returns whether it's remembered for next time.
    func add(_ task: String, to page: ActivitySnapshot) -> Bool {
        let tasks = [task] + tasks(for: page).filter { $0.lowercased() != task.lowercased() }
        guard let k = Self.key(page) else { now[page.contextKey] = tasks; return false }
        list.removeAll { $0.key == k }
        list.insert(PageLink(key: k, page: NotRight.pageName(page) ?? page.appName, place: Self.place(page), tasks: tasks, at: Date()), at: 0)
        list = Array(list.prefix(200))
        save()
        return true
    }

    func remove(_ l: PageLink) { list.removeAll { $0.key == l.key }; save() }
    func removeAllowed(_ key: String) { allowed[key] = nil; store?.set(allowed, forKey: "userAllowedKeys") }
    func forgetNow() { now = [:] }

    /// One page's links, for Undo.
    struct Saved { fileprivate let link: PageLink?, now: [String]? }
    func saved(_ page: ActivitySnapshot) -> Saved { Saved(link: Self.key(page).flatMap { k in list.first { $0.key == k } }, now: now[page.contextKey]) }
    func putBack(_ s: Saved, for page: ActivitySnapshot) {
        now[page.contextKey] = s.now
        guard let k = Self.key(page) else { return }
        list.removeAll { $0.key == k }
        if let l = s.link { list.insert(l, at: list.firstIndex { $0.at < l.at } ?? list.count) }
        save()
    }

    private func save() { if let store, let data = try? JSONEncoder().encode(list) { store.set(data, forKey: "pageLinks") } }

    /// Somewhere you do all sorts of things: a chat, a site's front page, a sign-in, a browser that doesn't tell its address.
    /// Linked for good, all of YouTube would be your lab report from then on.
    static func isGeneral(_ page: ActivitySnapshot) -> Bool {
        if WorkName.kind(page) != nil || DocNames.documentAddress(page.url) != nil { return false }
        if let b = page.bundleID, FocusEngine.distractionApps.contains(b) || ReminderEngine.chatApps.contains(b) || (page.url == nil && Browser.isBrowser(b)) { return true }
        if let u = page.url, ReminderEngine.chatSites.contains(where: u.contains) { return true }
        // On YouTube and the like, only one video, post or product is one thing. The rest are feeds.
        if FocusEngine.isDistraction(page), !isOneItem(page.url) { return true }
        return FocusEngine.isSignIn(page) || SitePage.isGeneric(title: ContextDetection.normalize(page.windowTitle) ?? "", url: page.url, app: page.appName)
    }
}

extension PageLinks {
    static func isOneItem(_ url: String?) -> Bool {
        (url ?? "").range(of: #"[?&]v=[\w-]|/(shorts|live|status|comments|videos?|pin|dp|gp/product|p|reel|itm|title|watch|embed|story|id|games?|g)/[\w-]+"#, options: .regularExpression) != nil
    }
}

/// What “Not right?” offers, and how it says it understood.
enum NotRight {
    /// The document's own name first, then others from today.
    static func choices(day: DayLog, current: String?, document: ActivitySnapshot?) -> [String] {
        var out = day.names(except: current)
        if let own = document.flatMap(pageName), own.count <= 60, own.lowercased() != current?.lowercased() {
            out.removeAll { $0.lowercased() == own.lowercased() }
            out.insert(own, at: 0)
        }
        return Array(out.prefix(4))
    }

    /// The page's or document's own name, if it says one.
    static func pageName(_ d: ActivitySnapshot) -> String? { WorkName.kind(d) == nil ? FocusEngine.titleTopic(d) : WorkName.documentName(d.windowTitle, app: d.appName) }

    /// A name for a button: whole words, and never so long that the other buttons don't fit.
    static func short(_ name: String, most: Int = 22) -> String {
        guard name.count > most else { return name }
        let cut = name.prefix(most)
        if name.dropFirst(most).first == " " { return cut + "…" }
        let words = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return (words.count >= most / 2 ? words : cut).trimmingCharacters(in: CharacterSet(charactersIn: " ,:;-–—")) + "…"
    }

    /// After an answer on a nudge.
    static func linked(_ page: ActivitySnapshot, to task: String, kept: Bool) -> String {
        "Got it. \(pageName(page).map { "“\($0)”" } ?? PageLinks.place(page)) is for \(task)\(kept ? "" : " for now")."
    }

    static func tidy(_ typed: String) -> String? {
        let t = typed.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : String(t.prefix(60))
    }

    static func thanks(_ name: String, document: ActivitySnapshot?, kept: Bool) -> String {
        guard kept, let document else { return "Got it. I'll call it \(name) for now." }
        return switch WorkName.kind(document) {
        case .document?, .pdf?: "Got it. This document is your \(name)."
        case .slides?: "Got it. These slides are your \(name)."
        case .spreadsheet?: "Got it. This spreadsheet is your \(name)."
        case .notes?: "Got it. These notes are your \(name)."
        case nil: "Got it. I'll remember this as \(name)."
        }
    }
}
