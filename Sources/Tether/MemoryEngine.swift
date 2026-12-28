import AppKit
import SwiftUI
import FoundationModels

// MARK: - Model outputs

@Generable
enum MemoryCategory: String, CaseIterable, Codable {
    case person, school, project, interest, goal, habit, place, tool
}

@Generable
struct MemoryItem {
    @Guide(description: "What it is about, 1 to 4 words, in words from the screens or conversations.")
    var name: String

    @Guide(description: "person, school (classes, tests, teachers), project, interest, goal, habit, place, or tool.")
    var category: MemoryCategory

    @Guide(description: "One short sentence about the user and this, using only what was shown.")
    var fact: String

    @Guide(description: "Name of another thing this is connected to. Empty if none.")
    var related: String
}

@Generable
struct MemoryBatch {
    @Guide(description: "Lasting facts about the user's own life. Most of the time there are none.", .maximumCount(3))
    var items: [MemoryItem]
}

// MARK: - Stored memory

struct MemoryNode: Codable, Identifiable {
    var id: String { key }
    var key: String
    var name: String
    var category: MemoryCategory
    var facts: [String]
    var related: [String]       // keys of connected nodes
    var mentions: Int
    var firstSeen: Date
    var lastSeen: Date
    /// The days it came up, as yyyy-MM-dd. Seen over days beats seen often in one evening.
    var days: [String]?
    /// You added or corrected it, so Tether never drops or changes it by itself.
    var byUser: Bool?
    /// Notes in your own words. Nothing Tether learns may contradict them.
    var mine: [String]?
    /// Names it had before you renamed it, so it's still recognized.
    var aka: [String]?

    var names: [String] { [name] + (aka ?? []) }
}

/// A note you corrected or deleted, as it was. It never comes back, unless you type it back in.
struct RemovedNote: Codable, Equatable {
    var key: String
    var names: [String]
    var text: String
}

/// One correction on the map, kept for a few seconds so you can take it back.
struct MapChange: Identifiable {
    let id = UUID()
    let words: String
    let before: MemoryNode
    let after: MemoryNode
    var removed: RemovedNote?
}

/// What happened to your reminders after a correction. With several matches Tether asks first.
struct MovedReminders: Identifiable {
    let id = UUID()
    let change: UUID
    var words: String
    var moves: [ReminderMove]
    var asking = false
    /// While asking: the note it's about, as it reads now, and what the reminders still say.
    var key = "", note = "", was: DateWords.Change? = nil
}

/// What's saved. `candidates` are things Tether has noticed but not enough to be sure of.
struct SavedMemory: Codable {
    var known: [String: MemoryNode]
    var candidates: [String: MemoryNode]
    /// Things you told Tether to forget. They never come back.
    var forgotten: [String]
    /// Optional, like every field added later: a file from an older version must still open.
    var removed: [RemovedNote]?
}

/// A second look at one suggested fact.
@Generable
struct FactCheck {
    @Guide(description: "True only if the text clearly shows this is about the user's own life: their class, project, friend, team, hobby or goal. False if it is about someone else, a website, a news story, a video or an advert.")
    var aboutTheUser: Bool

    @Guide(description: "True only if it will most likely still be true in a month.")
    var lasting: Bool

    @Guide(description: "True only if the text itself says it or shows it, without guessing.")
    var shownInText: Bool
}

/// Keeps model calls in order: the 2-second focus check always goes first; background work waits.
actor ModelGate {
    static let shared = ModelGate()
    private var foreground = 0
    func beginForeground() { foreground += 1 }
    func endForeground() { foreground = max(0, foreground - 1) }
    /// A command you gave goes before everything else.
    private var commands = 0
    func beginCommand() { commands += 1 }
    func endCommand() { commands = max(0, commands - 1) }
    func waitForCommands() async {
        while commands > 0 { try? await Task.sleep(for: .milliseconds(100)) }
    }
    func waitForQuiet() async {
        while foreground > 0 || commands > 0 { try? await Task.sleep(for: .milliseconds(250)) }
    }
}

// MARK: - Engine

/// Omi-style background assistants: learns lasting facts about you (memory) and says when you're due a break.
@MainActor
final class MemoryEngine: ObservableObject {
    weak var model: AppModel?

    @Published private(set) var nodes: [String: MemoryNode] = [:]
    @Published private(set) var recentlyLearned: [String] = []
    /// Noticed, but not proven yet: kept off the map.
    @Published private(set) var candidates: [String: MemoryNode] = [:]
    private var forgotten: [String] = []
    private(set) var removed: [RemovedNote] = []
    /// People you've really talked with, from Messages.
    private var talkedWith: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "talkedWith") ?? [])

    private var observations: [String] = []
    private var timer: Timer?
    private var lastExtract = Date.distantPast
    private var lastAdvice = Date.distantPast
    private var busy = false
    private var work: Task<Void, Never>?

    let extractEvery: TimeInterval = 300

    /// Nil in tests: nothing is read or saved.
    private let file: URL?
    /// The saved map is there but can't be read or copied: don't write over it.
    private(set) var locked = false

    nonisolated static var usual: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Tether")
        OnlyYou.folder(dir)
        return dir.appending(path: "memory.json")
    }

    init(file: URL? = AppModel.isTest ? nil : MemoryEngine.usual) {
        self.file = file
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return }
        guard let data = try? Data(contentsOf: file) else { Log.error("[memory] can't read the map; leaving its file alone"); locked = true; return }
        if let saved = try? JSONDecoder().decode(SavedMemory.self, from: data) {
            nodes = saved.known; candidates = saved.candidates; forgotten = saved.forgotten; removed = saved.removed ?? []
        } else if let old = try? JSONDecoder().decode([String: MemoryNode].self, from: data) {
            // Up to 0.1.4 nearly everything got in. Keep a copy, then hold the old map to the new rules.
            try? data.write(to: file.deletingLastPathComponent().appending(path: "memory-before-cleanup.json"), options: .withoutOverwriting)
            let clean = Self.cleaned(old, me: NSFullUserName())
            nodes = clean.known; candidates = clean.candidates
            Log.info("[memory] cleaned up: \(old.count) things → \(nodes.count) known, \(candidates.count) waiting for proof")
            save()
        } else {
            // Damaged, or from a newer Tether. Never write an empty map over it without a copy.
            let copy = file.deletingLastPathComponent().appending(path: "memory-unreadable-\(Int(Date().timeIntervalSince1970)).json")
            do { try data.write(to: copy); OnlyYou.file(copy) } catch { locked = true }
            Log.error("[memory] couldn't open the map; \(locked ? "leaving its file alone" : "kept a copy and started a new one")")
        }
    }

    /// Runs an old map through the gate: junk goes, the same thing under several names becomes one, and
    /// what isn't proven moves off the map.
    nonisolated static func cleaned(_ old: [String: MemoryNode], me: String) -> (known: [String: MemoryNode], candidates: [String: MemoryNode]) {
        var kept: [MemoryNode] = []
        for var n in old.values.sorted(by: { ($0.mentions, $1.key) > ($1.mentions, $0.key) }) {
            guard MemoryGate.problem(withName: n.name, category: n.category, me: me) == nil else { continue }
            n.facts = n.facts.map(MemoryGate.tidied).filter { MemoryGate.problem(withFact: $0, about: n.name, source: nil) == nil }
            // Old entries only have a first and a last day.
            if n.days == nil { n.days = Array(Set([AppModel.dayKey(n.firstSeen), AppModel.dayKey(n.lastSeen)])).sorted() }
            if let i = kept.firstIndex(where: { isSame($0, n) }) { kept[i] = joined(kept[i], n) } else { kept.append(n) }
        }
        var known: [String: MemoryNode] = [:], waiting: [String: MemoryNode] = [:]
        for n in kept {
            // The old map never stored the days, but this often over a week or more is proof enough.
            let steady = n.mentions >= 10 && n.lastSeen.timeIntervalSince(n.firstSeen) >= 5 * 86400
            if steady || MemoryGate.proven(n) { known[n.key] = n } else if n.mentions >= MemoryGate.sightingsNeeded { waiting[n.key] = n }
        }
        let onMap = Set(known.keys)
        for k in onMap { known[k]?.related.removeAll { !onMap.contains($0) || $0 == k } }
        for k in waiting.keys { waiting[k]?.related.removeAll { !onMap.contains($0) } }
        return (known, waiting)
    }

    nonisolated static func isSame(_ a: MemoryNode, _ b: MemoryNode) -> Bool {
        guard (a.category == .person) == (b.category == .person) else { return false }
        // Two different full names are two people, even if you once called one of them just “Maya”.
        if a.category == .person, MemoryGate.tokens(a.name).count > 1, MemoryGate.tokens(b.name).count > 1, !MemoryGate.samePerson(a.name, b.name) {
            return a.names.contains { x in b.names.contains { MemoryGate.tokens(x) == MemoryGate.tokens($0) } }
        }
        return a.names.contains { x in b.names.contains { a.category == .person ? MemoryGate.samePerson(x, $0) : MemoryGate.same(x, $0) } }
    }

    /// `a` keeps its name (a person takes the fuller one) and gains what `b` knew.
    nonisolated static func joined(_ a: MemoryNode, _ b: MemoryNode) -> MemoryNode {
        var k = a
        if a.byUser != true {
            // People get their fuller name, everything else the shorter one: "Precalc", not "Precalc practice".
            if a.category == .person { if b.name.count > a.name.count { k.name = b.name } }
            else if MemoryGate.tokens(b.name).count < MemoryGate.tokens(a.name).count { k.name = b.name }
        }
        k.facts = Array((a.facts + b.facts.filter { f in !a.facts.contains { alike($0, f) } }).prefix(max(maxFacts, a.facts.count)))   // your own notes are never cut
        k.related = Array(Set(a.related + b.related)).filter { $0 != a.key && $0 != b.key }
        k.mentions += b.mentions
        k.firstSeen = min(a.firstSeen, b.firstSeen); k.lastSeen = max(a.lastSeen, b.lastSeen)
        k.days = Array(Set((a.days ?? []) + (b.days ?? []))).sorted()
        k.byUser = a.byUser == true || b.byUser == true ? true : nil
        return k
    }

    nonisolated static let maxFacts = 6

    nonisolated static func alike(_ a: String, _ b: String) -> Bool {
        let x = ReminderEngine.words(a), y = ReminderEngine.words(b)
        return x.intersection(y).count * 10 >= max(1, min(x.count, y.count)) * 6
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.cycle() }
        }
    }

    func stop() { timer?.invalidate(); timer = nil; work?.cancel() }

    /// The 2-second focus check needs the on-device model now: stop background work; it retries shortly.
    func yieldToFocus() {
        guard let work, busy else { return }
        work.cancel()
        self.work = nil
        busy = false
        lastExtract = Date().addingTimeInterval(-extractEvery + 30)
        model?.setStatus(nil)
    }

    /// Anything Tether sees that might say something about you: screens, conversations, tasks.
    func observe(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > 10, observations.last != t else { return }
        observations.append(String(t.prefix(700)))
        if observations.count > 30 { observations.removeFirst(observations.count - 30) }
    }

    private func cycle() {
        guard !busy, Brain.isAvailable, ActivityMonitor.idleSeconds < 300 else { return }
        breakTip()
        if Date().timeIntervalSince(lastExtract) > extractEvery {
            busy = true
            work = Task {
                await snapshotCurrentScreen()
                await extract()
                busy = false
            }
        }
    }

    /// Someone you really have a conversation with, so their name can be trusted.
    func talked(with name: String) {
        guard name != "Friend", !talkedWith.contains(name) else { return }
        talkedWith.insert(name)
        UserDefaults.standard.set(Array(talkedWith), forKey: "talkedWith")
    }

    /// A name on a screen can be anyone: a player, a YouTuber, an author. People need to be in your
    /// contacts or your conversations.
    private func isRealContact(_ name: String) -> Bool {
        talkedWith.contains { MemoryGate.samePerson($0, name) } || model?.reminders.contacts.knows(name) == true
    }

    /// Your projects, as the second brain knows them.
    var projectNames: [String] { nodes.values.filter { $0.category == .project }.map(\.name) }

    /// What Tether is sure of about the people and things a conversation mentions; the most talked about first.
    func known(in text: String, people: Set<String>) -> [ReminderEngine.Known] { Self.known(in: text, people: people, nodes: Array(nodes.values)) }

    nonisolated static func known(in text: String, people: Set<String>, nodes: [MemoryNode]) -> [ReminderEngine.Known] {
        let said = Set(MemoryGate.tokens(text))
        return nodes.filter { n in
            if n.category == .person, people.contains(where: { $0 != "Friend" && MemoryGate.samePerson($0, n.name) }) { return true }
            return n.names.contains { let k = MemoryGate.core($0).filter { $0.count > 2 }; return !k.isEmpty && Set(k).isSubset(of: said) }
        }
        .sorted { ($0.mentions, $1.key) > ($1.mentions, $0.key) }.prefix(4)
        .map { n in .init(name: n.name, about: String(("\(n.name) (\(n.category.rawValue)): " + ((n.mine ?? []) + n.facts).prefix(2).joined(separator: " ")).prefix(180))) }
    }

    /// Every few minutes, also read whatever you're looking at (on-device OCR).
    private func snapshotCurrentScreen() async {
        guard let snap = model?.monitor.current, !snap.isPrivate, snap.bundleID != Bundle.main.bundleIdentifier,
              !FocusEngine.neutralApps.contains(snap.bundleID ?? "") else { return }
        model?.setStatus("Reading your screen…")
        if let text = await ScreenReader.readWindow(of: snap.pid, maxChars: 600, pageOnly: true) {
            observe("Screen of \(snap.oneLine):\n\(text)")
        }
    }

    private func extract() async {
        lastExtract = Date()
        guard observations.count >= 2 else { model?.setStatus(nil); return }
        let batch = observations
        observations.removeAll()
        model?.setStatus("Learning about you…")
        await ModelGate.shared.waitForQuiet()

        let known = nodes.values.sorted { $0.mentions > $1.mentions }.prefix(30).map(\.name).joined(separator: "; ")
        var prompt = Brain.nowLine + "\n"
        if !known.isEmpty { prompt += "Names already in the memory (use the same name for the same thing): \(known)\n" }
        let seen = String(batch.joined(separator: "\n---\n").prefix(3200))
        prompt += "\nWhat the user did recently:\n" + seen

        if Task.isCancelled { observations.insert(contentsOf: batch, at: 0); return }
        do {
            let session = LanguageModelSession(instructions: Self.memoryInstructions)
            let result = try await session.respond(to: prompt, generating: MemoryBatch.self,
                                                   options: GenerationOptions(temperature: 0.2)).content
            var learned: [String] = []
            for item in result.items {
                if Task.isCancelled { break }
                if let s = await consider(item, seen: seen) { learned.append(s) }
            }
            candidates = candidates.filter { Date().timeIntervalSince($0.value.lastSeen) < MemoryGate.candidateLife }
            save()
            Log.info("[memory] from \(batch.count) observations learned: \(learned.isEmpty ? "nothing new" : learned.joined(separator: " | "))")
            if !learned.isEmpty {
                recentlyLearned = Array((learned + recentlyLearned).prefix(12))
                model?.event("Learned: \(learned[0])")
                model?.tips.show(.map, action: BubbleAction(label: "Open the map", primary: true) { [weak self] in self?.model?.tab = .map; AppDelegate.openHome?() })
                model?.setStatus("Learned \(learned.count) new thing\(learned.count == 1 ? "" : "s")")
            } else {
                model?.setStatus(nil)
            }
        } catch _ where Task.isCancelled {
            observations.insert(contentsOf: batch, at: 0)
            Log.info("[memory] paused for a focus check")
        } catch {
            Log.error("Memory extraction failed: \(error)")
            model?.setStatus(nil)
        }
    }

    /// One suggestion from the AI: the gate, a second look, then proof over days. Returns what to announce, if anything.
    private func consider(_ item: MemoryItem, seen: String) async -> String? {
        let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,;:\"“”")))
        let fact = MemoryGate.tidied(item.fact)
        var why = MemoryGate.problem(withName: name, category: item.category, me: NSFullUserName())
        if why == nil, item.category == .person, !isRealContact(name) { why = "not someone you talk to" }
        if why == nil, !Self.appears(name, in: seen) { why = "wasn't there" }
        if why == nil, MemoryGate.isOpenApp(name, category: item.category, in: seen) { why = "just an open app" }
        if why == nil, forgotten.contains(where: { MemoryGate.same($0, name) || $0.lowercased() == name.lowercased() }) { why = "you said to forget it" }
        if let why { Log.info("[memory] skipped \(name): \(why)"); return nil }

        // A weak fact is thrown out, but the sighting still counts as proof that the thing is part of your life.
        var good: String?
        if let why = MemoryGate.problem(withFact: fact, about: name, source: seen) {
            Log.info("[memory] skipped a fact about \(name): \(why)")
        } else {
            await ModelGate.shared.waitForQuiet()
            guard let c = try? await Self.check(fact: fact, name: name, seen: seen) else { return nil }
            guard c.aboutTheUser else { Log.info("[memory] skipped \(name): not about you"); return nil }
            if c.lasting && c.shownInText { good = fact } else { Log.info("[memory] skipped a fact about \(name): \(c.lasting ? "a guess" : "won't last")") }
        }
        if Task.isCancelled { return nil }
        let result = Self.record(name: name, category: item.category, fact: good, related: item.related, day: AppModel.dayKey(), at: Date(),
                                 known: nodes, candidates: candidates, removed: removed)
        nodes = result.known; candidates = result.candidates
        return result.news
    }

    nonisolated static func check(fact: String, name: String, seen: String) async throws -> FactCheck {
        let session = LanguageModelSession(instructions: """
            You check one suggested fact before it goes into a private memory about a student's own life. \
            Read the text and decide strictly. A missing fact is fine; a wrong or pointless one is not.
            """)
        return try await session.respond(to: "Suggested fact about \(name): \(fact)\n\nThe text it came from:\n\"\"\"\n\(seen)\n\"\"\"",
                                         generating: FactCheck.self, options: GenerationOptions(sampling: .greedy)).content
    }

    nonisolated static func appears(_ name: String, in text: String) -> Bool {
        let key = MemoryGate.core(name), there = Set(MemoryGate.tokens(text))
        return !key.isEmpty && key.allSatisfy { k in there.contains { $0 == k || (k.count >= 5 && $0.hasPrefix(k)) } }
    }

    /// Adds one sighting. New things start as candidates and move to the map when they're proven.
    nonisolated static func record(name: String, category: MemoryCategory, fact: String?, related: String, day: String, at now: Date,
                                   known: [String: MemoryNode], candidates: [String: MemoryNode], removed: [RemovedNote] = [])
        -> (known: [String: MemoryNode], candidates: [String: MemoryNode], news: String?) {
        var known = known, candidates = candidates
        func carries(_ n: MemoryNode) -> Bool { n.names.contains { $0.lowercased() == name.lowercased() } }
        // The plain key may belong to something that was renamed since.
        var key = name.lowercased()
        while let n = known[key], !carries(n) { key += " 2" }
        let sighting = MemoryNode(key: key, name: name, category: category, facts: [], related: [],
                                  mentions: 1, firstSeen: now, lastSeen: now, days: [day])
        let same = known.values.filter { isSame($0, sighting) }.sorted { $0.key < $1.key }
        let wasKnown = same.first { category == .person ? MemoryGate.samePerson($0.name, name) : MemoryGate.same($0.name, name) } ?? same.first ?? known[sighting.key]
        var node = (wasKnown ?? candidates.values.first { isSame($0, sighting) }).map { joined($0, sighting) } ?? sighting
        if wasKnown == nil { node.category = category }   // still settling: go with the latest look
        var isNewFact = false
        if let fact, !node.facts.contains(where: { alike($0, fact) }), node.facts.count < maxFacts, !MemoryGate.corrected(fact, about: node, known: known, removed: removed) {
            node.facts.append(fact)
            isNewFact = true
        }
        // Links only go to things already on the map; a mention never creates a new thing.
        if let other = known.values.first(where: { $0.key != node.key && !related.isEmpty && ($0.name.lowercased() == related.lowercased() || MemoryGate.same($0.name, related)) }) {
            if !node.related.contains(other.key) { node.related.append(other.key) }
            if !other.related.contains(node.key) { known[other.key]?.related.append(node.key) }
        }
        guard wasKnown != nil || MemoryGate.proven(node) else {
            candidates[node.key] = node
            return (known, candidates, nil)
        }
        // Something noted while it was waiting may have been corrected elsewhere since.
        if wasKnown == nil {
            node.facts = node.facts.filter { !MemoryGate.corrected($0, about: node, known: known, removed: removed) }
        }
        candidates[node.key] = nil
        known[node.key] = node
        return (known, candidates, wasKnown == nil ? node.facts.last ?? node.name : isNewFact ? fact : nil)
    }

    nonisolated static func looksSensitive(_ s: String) -> Bool {
        let l = s.lowercased()
        let words = ["password", "passcode", "ssn", "social security", "credit card", "bank account", "pin code",
                     "verification code", "diagnos", "medication", "address is"]
        return words.contains { l.contains($0) } || l.range(of: #"\d{6,}"#, options: .regularExpression) != nil
    }

    /// `--mapdemo`: fills the map with made-up examples in memory only (never saved), for checking the UI.
    var isSample = false
    func loadSample() {
        isSample = true
        let rows: [(String, MemoryCategory, String, [String], Int)] = [
            ("Maya", .person, "Lab partner in chemistry.", ["chemistry"], 5),
            ("Leo", .person, "Plays bass in the band.", ["band"], 3),
            ("Chemistry", .school, "Working on a lab report about hydrates.", ["maya"], 8),
            ("History essay", .school, "Writing about the building of the Panama Canal.", [], 6),
            ("Spanish", .school, "Practices irregular verbs before quizzes.", ["flashcards"], 4),
            ("Band", .interest, "Rehearses on Thursdays.", ["leo"], 5),
            ("Flashcards", .tool, "Makes flashcards for vocabulary.", ["spanish"], 3),
            ("Robot arm", .project, "Building a small robot arm with two servos.", ["robotics club"], 5),
            ("Robotics club", .place, "Meets in the workshop after school.", ["robot arm"], 4),
            ("Summer internship", .goal, "Applying for an internship at an engineering office.", ["robot arm"], 2),
            ("Morning runs", .habit, "Often goes running before breakfast.", [], 3),
        ]
        var n: [String: MemoryNode] = [:]
        for (name, cat, fact, rel, m) in rows {
            n[name.lowercased()] = MemoryNode(key: name.lowercased(), name: name, category: cat, facts: [fact], related: rel,
                                              mentions: m, firstSeen: Date(), lastSeen: Date())
        }
        nodes = n
        recentlyLearned = rows.prefix(4).map(\.2)
    }

    /// Your corrections from the map. Tether keeps them; later learning adds to them but never overrides.
    func setCategory(_ key: String, _ category: MemoryCategory) {
        guard nodes[key] != nil else { return }
        nodes[key]?.category = category
        nodes[key]?.byUser = true
        save()
    }

    func addNote(_ key: String, _ text: String) {
        let t = DateWords.settled(text.trimmingCharacters(in: .whitespacesAndNewlines), now: Date()).text
        guard !t.isEmpty, nodes[key] != nil else { return }
        nodes[key]?.facts.removeAll { $0 == t }
        nodes[key]?.facts.insert(t, at: 0)
        nodes[key]?.mine = (nodes[key]?.mine ?? []).filter { $0 != t } + [t]
        removed.removeAll { $0.key == key && $0.text.lowercased() == t.lowercased() }
        nodes[key]?.lastSeen = Date()
        nodes[key]?.byUser = true
        save()
    }

    @Published private(set) var lastChange: MapChange?
    /// Shown until you've had time to see them, however long it takes you to look.
    @Published private(set) var moved: [MovedReminders] = []
    private var takenBack: UUID?
    /// Your version replaces the old one for good (`new` nil: the note goes). A reminder Tether made with the same wrong date moves too.
    func fixNote(_ key: String, _ old: String, to new: String?) {
        let typed = new?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard typed != "", typed != old, let before = nodes[key], before.facts.contains(old) else { return }
        let real = typed.map { DateWords.settled($0, was: old, now: Date()) }, t = real?.text
        guard t != old else { return }
        let gone = RemovedNote(key: key, names: before.names, text: old)
        // An open question about this note would move them to a date that's wrong too.
        let open = moved.first { $0.asking && $0.key == key && $0.note == old }?.was
        moved.removeAll { $0.asking && $0.key == key && $0.note == old }
        let change = changed(before, Self.fixed(before, old, to: t), t == nil ? "Note deleted" : "Note changed", removed: gone)
        recentlyLearned = recentlyLearned.compactMap { $0 == old ? t : $0 }
        guard let t, real?.sure == true, var c = DateWords.change(from: old, to: t, now: Date()), let reminders = model?.reminders else { return }
        if let open {
            c.from = open.from
            if let time = open.oldTime { c.oldTime = time; c.newTime = c.newTime ?? open.newTime }
            guard c.from != c.to else { return }
        }
        Task { [c] in
            let people = (Array(nodes.values) + Array(candidates.values)).filter { $0.category == .person }.map(\.name)
            let moves = await reminders.movesFor(c, item: before, note: old, people: people)
            guard !moves.isEmpty, takenBack != change.id, nodes[key]?.facts.contains(t) == true else { return }   // you may have changed it again
            if moves.count > 1 {
                moved.append(MovedReminders(change: change.id, words: ReminderFix.question(moves), moves: moves, asking: true, key: key, note: t, was: c))
                AccessibilityNotification.Announcement(ReminderFix.question(moves)).post()
            } else { move(moves, for: change.id) }
        }
    }

    private func move(_ moves: [ReminderMove], for change: UUID) {
        guard let done = model?.reminders.move(moves), !done.isEmpty else { return }
        let words = ReminderFix.words(done)
        moved.append(MovedReminders(change: change, words: words, moves: done))
        model?.event(words)
        AccessibilityNotification.Announcement(words + ". Undo is available.").post()
    }

    /// Your answer when several reminders matched.
    func answer(_ m: MovedReminders, yes: Bool) {
        dismiss(m)
        if yes { move(m.moves, for: m.change) }
    }

    func dismiss(_ m: MovedReminders) { moved.removeAll { $0.id == m.id } }

    nonisolated static func fixed(_ node: MemoryNode, _ old: String, to new: String?) -> MemoryNode {
        var n = node
        let i = n.facts.firstIndex(of: old) ?? 0
        n.facts.removeAll { $0 == old || $0 == new }
        if let new { n.facts.insert(new, at: min(i, n.facts.count)) }
        n.mine = (n.mine ?? []).filter { $0 != old && $0 != new } + (new.map { [$0] } ?? [])
        n.byUser = true
        return n
    }

    /// Returns what's in the way, if it can't have that name.
    func rename(_ key: String, to name: String) -> String? {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let before = nodes[key], t != before.name else { return nil }
        if let other = nodes.values.first(where: { $0.key != key && $0.name.lowercased() == t.lowercased() }) { return "You already have “\(other.name)”." }
        var after = before
        after.name = t
        after.aka = before.names.filter { $0 != t }
        after.byUser = true
        changed(before, after, "Renamed to “\(t)”")
        return nil
    }

    @discardableResult
    private func changed(_ before: MemoryNode, _ after: MemoryNode, _ words: String, removed gone: RemovedNote? = nil) -> MapChange {
        let c = MapChange(words: words, before: before, after: after, removed: gone)
        removed.removeAll { $0.key == after.key && after.facts.contains($0.text) }
        if let gone { removed.append(gone) }
        nodes[after.key] = after
        lastChange = c
        save()
        AccessibilityNotification.Announcement(words + ". Undo is available.").post()
        clear(after: 10) { [weak self] in if self?.lastChange?.id == c.id { self?.lastChange = nil } }
        return c
    }

    /// VoiceOver needs a moment longer to get to the button.
    private func clear(after seconds: Double, _ done: @escaping () -> Void) {
        guard !AppModel.isTest else { return }
        let wait = NSWorkspace.shared.isVoiceOverEnabled ? max(30, seconds) : seconds
        Task { try? await Task.sleep(for: .seconds(wait)); done() }
    }

    /// Takes back the last correction, and any reminder it moved. What was learned in between stays.
    func undoChange() {
        guard let c = lastChange else { return }
        lastChange = nil; takenBack = c.id
        removed.removeAll { $0 == c.removed }
        if let now = nodes[c.before.key] {
            nodes[now.key] = Self.undone(c, now: now)
            for (old, new) in zip(c.before.facts, c.after.facts) where old != new && c.before.facts.count == c.after.facts.count {
                recentlyLearned = recentlyLearned.map { $0 == new ? old : $0 }
            }
            save()
        }
        for m in moved where m.change == c.id { if m.asking { dismiss(m) } else { undoMoved(m) } }
    }

    nonisolated static func undone(_ c: MapChange, now: MemoryNode) -> MemoryNode {
        func back(_ part: (MemoryNode) -> [String]?) -> [String]? {
            let new = (part(now) ?? []).filter { !(part(c.after) ?? []).contains($0) && !(part(c.before) ?? []).contains($0) }
            return part(c.before) == nil && new.isEmpty ? nil : (part(c.before) ?? []) + new
        }
        var n = now
        n.name = c.before.name
        n.facts = back(\.facts) ?? []
        n.mine = back(\.mine); n.aka = back(\.aka)
        if now.category == c.after.category, now.facts == c.after.facts { n.byUser = c.before.byUser }
        return n
    }

    func undoMoved(_ m: MovedReminders) {
        dismiss(m)
        guard let model else { return }
        let back = model.reminders.putBack(m.moves), left = m.moves.filter { !back.contains($0) }
        if !back.isEmpty { model.event("Put back: " + back.map(\.before.title).joined(separator: ", ")) }
        if !left.isEmpty { model.event("Changed since, so Tether left it alone: " + left.map(\.after.title).joined(separator: ", ")) }
    }

    /// For drawing the lines (--viewshot).
    func pretend(_ facts: [String], for key: String, change words: String, moved line: String) {
        guard var n = nodes[key] else { return }
        n.facts = facts; nodes[key] = n
        let c = MapChange(words: words, before: n, after: n)
        lastChange = c; moved = [MovedReminders(change: c.id, words: line, moves: [], asking: line.contains("?"))]
    }

    /// Something you add yourself needs no proof.
    @discardableResult
    func add(_ name: String) -> String? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return nil }
        var key = n.lowercased()
        // Something that used to be called this keeps its new name; this is another thing.
        while let other = nodes[key], other.name.lowercased() != n.lowercased() {
            nodes[key]?.aka = other.aka?.filter { $0.lowercased() != n.lowercased() }
            key += " 2"
        }
        forgotten.removeAll { $0.lowercased() == n.lowercased() || MemoryGate.same($0, n) }
        var node = nodes[key] ?? candidates[key] ?? MemoryNode(key: key, name: n, category: .interest, facts: [], related: [], mentions: 1,
                                                               firstSeen: Date(), lastSeen: Date(), days: [AppModel.dayKey()])
        node.byUser = true
        candidates[key] = nil
        nodes[key] = node
        save()
        return key
    }

    func forget(_ key: String) {
        let facts = nodes[key]?.facts ?? []
        let names = nodes[key]?.names ?? []
        recentlyLearned.removeAll { facts.contains($0) || names.contains($0) }
        moved.removeAll { $0.asking && $0.key == key }
        forgotten += nodes[key]?.names ?? []
        nodes[key] = nil
        for k in nodes.keys { nodes[k]?.related.removeAll { $0 == key } }
        save()
    }

    private func save() {
        guard !isSample, !locked, let file else { return }
        let all = SavedMemory(known: nodes, candidates: candidates, forgotten: forgotten, removed: removed)
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: file, options: .atomic); OnlyYou.file(file) }
    }

    // MARK: Advice

    /// Tips are facts from the clock, not AI: the on-device model made numbers up and repeated itself.
    private func breakTip() {
        guard let model, let sitting = model.focus.sitting else { return }
        guard Self.breakDue(sitting: sitting, sinceLastTip: Date().timeIntervalSince(lastAdvice)) else { return }
        lastAdvice = Date()
        model.showAdvice("You've been on your Mac for \(Self.spoken(sitting)) without a break. Take 5?")
    }

    nonisolated static func breakDue(sitting: TimeInterval, sinceLastTip: TimeInterval) -> Bool {
        sitting >= 60 * 60 && sinceLastTip >= 60 * 60
    }

    nonisolated static func spoken(_ seconds: TimeInterval) -> String {
        let m = Int(seconds / 60), h = m / 60
        if h == 0 { return "\(m) minutes" }
        return "\(h) hour\(h == 1 ? "" : "s")" + (m % 60 == 0 ? "" : " \(m % 60) min")
    }

    nonisolated static let memoryInstructions = """
        You keep a small, private memory about the user, a high-school student, from what they do on their Mac \
        ("Me" is the user). Only the few things that matter in their life belong in it: people they are close \
        to, classes they take, projects they build, teams they are on, hobbies, and goals they are working toward.
        Most of what is on a screen does not belong. Return nothing when unsure; an empty answer is normal.
        Never return an app, a website, a file, a window title, a single assignment, or a general word. \
        Never return something the user only looked at once. Only people the user knows go under person.
        The name is the short, proper name of the thing. The fact says what it is to the user and would still \
        be true in a month. Never record passwords, codes, addresses, money or health details.
        """
}
