import AppKit
import EventKit

/// Turns promises and requests in your conversations into Apple Reminders, without asking.
/// Source: new iMessages (chat.db). Every reminder starts from one new message YOU sent: a promise ("I'll…"),
/// a yes to someone's request, or "remind me". Code picks that message; the AI only judges and words it.
@MainActor
final class ReminderEngine {
    weak var model: AppModel?

    let messages = MessagesStore()
    let store = EKEventStore()
    let contacts = ContactBook()

    /// Contact name if we know the handle, otherwise "Friend" for bare numbers/emails.
    func personName(_ handle: String) -> String {
        contacts.name(for: handle) ?? Self.displayName(handle)
    }

    private var lastRowID: Int64 = 0
    private var pollTimer: Timer?
    /// Chats with new messages, waiting for the conversation to settle before we read them.
    private var pendingChats: [Int64: (firstSeen: Date, lastSeen: Date, oldest: Int64, newest: Int64)] = [:]
    private var screenSeen: [String: (hash: Int, at: Date)] = [:]
    private var busy = false
    /// Messages of yours that sound like a job, waiting for the AI.
    private var waiting: [Waiting] = []
    /// Messages from Me already looked at, so one message can only ever make one reminder.
    private var handled: [Int64] = []

    struct Waiting: Codable, Equatable {
        let chat: Int64, message: Int64
        /// "I'll send it" often happens right away, so a promise without a time gets a few minutes first.
        let from: Date
        /// Someone asked this of Me: only ever a suggestion.
        var asked: Bool?
    }

    /// How far Tether got in your messages: numbers only, no words. Kept so a restart picks up where it stopped.
    struct Place: Codable, Equatable {
        var last: Int64
        var waiting: [Waiting] = []
        var handled: [Int64] = []
    }
    nonisolated static let placeKey = "messagesPlace"
    /// Older than this is history, also when iCloud only brings it to this Mac now.
    nonisolated static let catchUp: TimeInterval = 7 * 86400
    nonisolated static let patience: TimeInterval = 15 * 60

    private(set) var recentTitles: [String] = UserDefaults.standard.stringArray(forKey: "recentReminderTitles") ?? []

    static let chatApps: Set<String> = [
        "net.whatsapp.WhatsApp", "com.hnc.Discord", "com.tinyspeck.slackmacgap", "ru.keepcoder.Telegram",
        "com.facebook.archon", "com.microsoft.teams2", "org.whispersystems.signal-desktop",
    ]
    static let chatSites = ["instagram.com/direct", "web.whatsapp.com", "discord.com/channels", "messenger.com",
                            "snapchat.com", "app.slack.com", "teams.microsoft.com", "mail.google.com"]

    var hasReminderAccess: Bool { EKEventStore.authorizationStatus(for: .reminder) == .fullAccess }

    func requestReminderAccess() async -> Bool {
        (try? await store.requestFullAccessToReminders()) ?? false
    }

    func start() {
        let newest = messages.maxRowID() ?? 0
        let saved = UserDefaults.standard.data(forKey: Self.placeKey).flatMap { try? JSONDecoder().decode(Place.self, from: $0) }
        let place = Self.resume(saved, newest: newest)
        lastRowID = place.last; waiting = place.waiting; handled = place.handled
        Log.info("[imsg] chat.db \(messages.canRead ? "readable" : "NOT readable"), starting after message \(lastRowID)" + (newest > lastRowID ? ", catching up on \(newest - lastRowID) from while Tether was closed" : ""))
        pollTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollMessages() }
        }
        savePlace()
    }

    /// Where to begin: where it stopped, or now if it never ran or Messages started over with its numbers.
    nonisolated static func resume(_ saved: Place?, newest: Int64) -> Place {
        guard let saved, saved.last > 0, saved.last <= newest else { return Place(last: newest) }
        return saved
    }

    /// Paused by you: what comes in now is never looked at, not later either.
    func stop() {
        pollTimer?.invalidate(); pollTimer = nil
        pendingChats = [:]; waiting = []
        if !AppModel.isTest { UserDefaults.standard.removeObject(forKey: Self.placeKey) }
    }

    private func savePlace() {
        // No access yet: nothing was read, so there's no place to come back to.
        guard !AppModel.isTest, pollTimer != nil, lastRowID > 0 else { return }
        // Chats still settling are read again after a restart.
        let last = min(lastRowID, pendingChats.values.map { $0.oldest - 1 }.min() ?? lastRowID)
        handled = Array(handled.suffix(500))
        if let d = try? JSONEncoder().encode(Place(last: last, waiting: waiting, handled: handled)) { UserDefaults.standard.set(d, forKey: Self.placeKey) }
    }

    // MARK: iMessage

    private func pollMessages() {
        let now = Date()
        // Access was only just turned on: begin now, not at your first message ever.
        if lastRowID == 0 { lastRowID = messages.maxRowID() ?? 0; savePlace(); return }
        var count = 0
        for _ in 0..<3 {   // after days away the rest follows in the next rounds
            let (new, last) = messages.page(after: lastRowID)
            guard last > lastRowID else { break }
            lastRowID = last; count += new.count
            for m in new where m.chatID != 0 && now.timeIntervalSince(m.date) < Self.catchUp {
                let p = pendingChats[m.chatID]
                pendingChats[m.chatID] = (p?.firstSeen ?? now, now, min(p?.oldest ?? m.rowID, m.rowID), max(p?.newest ?? 0, m.rowID))
            }
        }
        if count > 0 { Log.info("[imsg] \(count) new message(s)") }
        // A chat is ready when it has gone quiet for 45 s, or after 3 minutes of steady chatting.
        let ready = pendingChats.filter { now.timeIntervalSince($0.value.lastSeen) > 45 || now.timeIntervalSince($0.value.firstSeen) > 180 }
        for (chat, p) in ready { pendingChats[chat] = nil; read(chat, from: p.oldest, to: p.newest) }
        if count > 0 || !ready.isEmpty { savePlace() }
        work()
    }

    private func chatName(_ convo: [ChatMessage]) -> String {
        let other = personName(convo.first(where: { !$0.isFromMe })?.sender ?? "")
        let chat = personName(convo.first?.chatName ?? "")
        return chat != "Friend" ? chat : other
    }

    private func lines(_ convo: [ChatMessage], with name: String, new: (ChatMessage) -> Bool) -> [Line] {
        convo.map { m in
            Line(fromMe: m.isFromMe, isNew: new(m), text: String(m.text.prefix(!m.isFromMe && m.text.contains("\n") ? 1500 : 300)),
                 who: m.isFromMe ? "Me" : (m.sender.isEmpty ? name : personName(m.sender)), date: m.date, hasFile: m.hasFile)
        }
    }

    /// Picks the messages of yours that sound like a job. Code only; the AI looks at those later.
    private func read(_ chat: Int64, from first: Int64, to last: Int64) {
        let convo = messages.chat(chat, from: first, to: last, before: 8)
        guard !convo.isEmpty else { return }
        let name = chatName(convo), oldest = Date().addingTimeInterval(-Self.catchUp)
        let lines = lines(convo, with: name) { $0.rowID >= first && $0.date > oldest && !handled.contains($0.rowID) }
        // The people who wrote, not the chat's name: a group's name isn't a person.
        for s in Set(convo.filter { !$0.isFromMe && !$0.sender.isEmpty }.map(\.sender)) { model?.memory.talked(with: personName(s)) }
        model?.memory.observe("Conversation with \(name):\n" + String(lines.suffix(14).map { "\($0.who): \($0.text)" }.joined(separator: "\n").suffix(660)))
        let (found, skipped) = Self.look(at: lines)
        for c in found {
            let m = convo[c.index]
            handled.append(m.rowID)
            waiting.append(Waiting(chat: chat, message: m.rowID, from: c.timed ? m.date : m.date.addingTimeInterval(Self.patience)))
        }
        Self.logLook(found.count, skipped)
        let asks = Self.isMachine(convo) ? [] : Self.asks(in: lines, promised: found)
        for i in asks {
            handled.append(convo[i].rowID)
            waiting.append(Waiting(chat: chat, message: convo[i].rowID, from: convo[i].date.addingTimeInterval(Self.patience), asked: true))
        }
        if !asks.isEmpty { Log.info("[ask] \(asks.count) message(s) might ask something of me") }
    }

    /// Why messages were passed over: numbers and reasons, never what they say.
    nonisolated static func logLook(_ found: Int, _ skipped: [Skip: Int]) {
        guard found > 0 || !skipped.isEmpty else { return }
        let why = skipped.sorted { ($1.value, $0.key.rawValue) < ($0.value, $1.key.rawValue) }.map { "\($0.value) \($0.key.rawValue)" }.joined(separator: ", ")
        Log.info("[remind] of my \(found + skipped.values.reduce(0, +)) new message(s), \(found) could be a job" + (why.isEmpty ? "" : "; passed over: \(why)"))
    }

    /// One at a time, oldest first, whenever the AI is free.
    private func work() {
        guard !busy, Brain.isAvailable, waiting.contains(where: { $0.from <= Date() }) else { return }
        busy = true
        Task {
            defer { busy = false }
            while pollTimer != nil, let i = waiting.firstIndex(where: { $0.from <= Date() }) {
                let w = waiting[i]
                await ModelGate.shared.waitForQuiet()
                guard pollTimer != nil else { return }
                let convo = messages.chat(w.chat, from: w.message, to: w.message, before: 12, after: 10)
                let name = chatName(convo), all = lines(convo, with: name) { $0.rowID == w.message }
                if w.asked == true {
                    if let i = all.firstIndex(where: \.isNew), let model {
                        do {
                            for (n, r) in try await Self.judgeAsks(i, in: all, with: name) where pollTimer != nil && !isDuplicate(r.title) {
                                model.missed.suggest(MissedTask(id: Self.askID(w.message, n), title: r.title, due: r.due, source: "Messages · \(name)", said: all[i].date, asked: true))
                            }
                        } catch { Log.error("Request check failed: \(error)") }
                    }
                } else if let c = Self.look(at: all).found.first {
                    do {
                        if let r = try await Self.judge(c, in: all, with: name, knows: background(all, name)), pollTimer != nil {
                            if isDuplicate(r.title) { Log.info("[remind] dropped, duplicate: \(r.title)") } else { add(title: r.title, due: r.due, source: "Messages · \(name)") }
                        }
                    } catch { Log.error("Reminder check failed: \(error)") }
                }
                waiting.removeAll { $0 == w }
                savePlace()
            }
        }
    }

    /// Reads everything since that day again and lists the jobs in it. Adds nothing, and doesn't touch the usual reading.
    /// `onlyAsks`: only what others asked of me.
    func recheck(since day: Date, into missed: MissedTasks, onlyAsks: Bool = false) async {
        guard missed.progress == nil else { return }
        missed.began()
        defer { missed.ended() }
        guard messages.canRead, Brain.isAvailable else { return }
        // Off the main thread: days of messages take a moment.
        let store = messages
        let chats = await Task.detached { () -> [[ChatMessage]] in
            var at = store.lastRowID(before: day), all: [ChatMessage] = []
            for _ in 0..<100 { let (new, last) = store.page(after: at, limit: 1000); guard last > at else { break }; at = last; all += new }
            return Dictionary(grouping: all.filter { $0.chatID != 0 && $0.date >= day }, by: \.chatID).values.map { $0.sorted { $0.date < $1.date } }
        }.value
        var found: [(c: Candidate, lines: [Line], name: String, id: Int64)] = [], skipped: [Skip: Int] = [:]
        var asks: [(i: Int, lines: [Line], name: String, id: Int64)] = []
        for convo in chats {
            let name = chatName(convo), all = lines(convo, with: name) { _ in true }
            let (some, not) = Self.look(at: all)
            skipped.merge(not, uniquingKeysWith: +)
            if !onlyAsks { found += some.map { ($0, all, name, convo[$0.index].rowID) } }
            if !Self.isMachine(convo) { asks += Self.asks(in: all, promised: some).map { ($0, all, name, convo[$0].rowID) } }
        }
        Log.info("[recheck] \(chats.map(\.count).reduce(0, +)) messages in \(chats.count) chats since \(day.formatted(date: .abbreviated, time: .omitted))")
        Self.logLook(found.count, skipped)
        for (i, f) in found.enumerated() {
            missed.step(i, of: found.count + asks.count)
            await ModelGate.shared.waitForQuiet()
            do {
                guard let r = try await Self.judge(f.c, in: f.lines, with: f.name, knows: background(Array(f.lines[max(0, f.c.index - 6)...min(f.lines.count - 1, f.c.index + 8)]), f.name), past: true) else { continue }
                guard !isDuplicate(r.title), !missed.knows(r.title) else { Log.info("[recheck] already have: \(r.title)"); continue }
                missed.found(MissedTask(id: f.id, title: r.title, due: r.due, source: "Messages · \(f.name)", said: f.lines[f.c.index].date))
            } catch { Log.error("Recheck: \(error)") }
        }
        var why: [String: Int] = [:]
        for convo in chats {
            let all = lines(convo, with: chatName(convo)) { _ in true }
            for i in all.indices where !all[i].fromMe { for p in Self.split(all, at: i) { if let w = Self.passedOver(p.at, in: p.lines, promised: []) { why[w, default: 0] += 1 } } }
        }
        Log.info("[recheck] theirs passed over: " + why.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", "))
        // The newest ones: only a handful is shown.
        asks.sort { $0.lines[$0.i].date > $1.lines[$1.i].date }
        Log.info("[recheck] \(asks.count) message(s) might ask something of me")
        for (n, a) in asks.enumerated() where Date().timeIntervalSince(a.lines[a.i].date) < MissedTasks.days * 86400 {
            guard missed.list.filter({ $0.asked == true }).count < MissedTasks.most else { break }
            missed.step(found.count + n, of: found.count + asks.count)
            await ModelGate.shared.waitForQuiet()
            do {
                for (n, r) in try await Self.judgeAsks(a.i, in: a.lines, with: a.name) where !isDuplicate(r.title) {
                    missed.suggest(MissedTask(id: Self.askID(a.id, n), title: r.title, due: r.due, source: "Messages · \(a.name)", said: a.lines[a.i].date, asked: true))
                }
            } catch { Log.error("Recheck: \(error)") }
        }
        Log.info("[recheck] done: \(missed.list.count) on the list, from \(found.count) of mine and \(asks.count) of theirs")
    }

    /// What the second brain knows about the people and things in this conversation.
    private func background(_ lines: [Line], _ name: String) -> [Known] {
        model?.memory.known(in: lines.map(\.text).joined(separator: "\n"), people: Set(lines.filter { !$0.fromMe }.map(\.who) + [name])) ?? []
    }

    struct Known: Equatable {
        let name: String
        let about: String
    }

    /// One numbered message, as the scan sees it.
    struct Line {
        let fromMe: Bool
        let isNew: Bool
        var text: String
        var who = "Friend"
        var date = Date()
        var hasFile = false
    }

    // MARK: Which messages put a job on Me

    /// Me saying Me will do something.
    nonisolated static let promise = #"\b(i'?ll|i will|i'?m (gonna|going to|gunna)|i'?ma|imma|lemme|let me)\b(?! (know|see|be|think|try|let|cry|die|pass|admit)\b)"#
    nonisolated static let remindMe = #"\b(remind me|don'?t let me forget)\b"#
    /// A yes that opens the message.
    nonisolated static let yes = #"^\W*(ok(ay)?|kk?|sure|yes|yeah?|yea|yep|yup|ye|bet|will do|sounds good|got (it|you|u)|on it|for sure|deal|alright|aight|ofc|of course|np|no problem|down|i'?m down|say less)\b|^\W*(👍|✅|🫡)"#
    nonisolated static let backingOut = #"\b(can'?t|cannot|won'?t|don'?t think|maybe|might|idk|probably not|nah|nope|jk|lol jk|if i)\b"#
    /// Me handing the job to someone else.
    nonisolated static let telling = #"\b(can|could|will|would) (you|u|yo?u guys|y'?all)\b|\b(you|u) (need|have|gotta|should|better)\b|\b(make sure|don'?t forget|remember to|remind (him|her|them|every\w+|the|ur|your))\b"#
    /// Someone asking Me for something or proposing a plan.
    nonisolated static let asking = #"\b(can|could|will|would) (you|u)\b|\b(you|u) (need|have|gotta|should|free|down)\b|\b(pls|plz|please|make sure|don'?t forget|remember to|wanna|want to|let'?s|lets|need you|need u)\b|\?"#
    /// The other person offering to do it: "should i bring the snacks?" A yes to that leaves the job with them.
    nonisolated static let offering = #"\b((should|shall|could) i|(want|need) me to|do i (need|have) to|i (can|could|will)|i'll)\b"#
    nonisolated static let askingMe = #"\b(can|could|will|would) (you|u)\b|\b(you|u) (need|have|gotta|should)\b|\bif (you|u)\b"#

    /// Happening as they type: nothing to remember.
    nonisolated static let rightNow = #"\b(rn|right now|now|rq|real quick|in a (sec|second|min|minute|bit)|one sec|hold on|brb|omw|on my way|in (like )?\d+ ?(s|secs?|seconds?|m|mins?|minutes?))\b"#
    /// Things you do for someone or have to get done. Without a time, only a promise of one of these counts.
    nonisolated static let job = #"\b(send|bring|make|finish|fix|order|buy|pick|drop|email|call|print|ask|sign|submit|upload|write|set|pay|return|mail|book|schedule|share|edit|design|build|record|cancel|turn|fill|look into|update|help|invite|add|get|do|venmo|clean|pack|check|give|find|figure out|talk to|tell|grab|deliver|review|apply|register|text)\b"#
    /// Words that don't say what the job is about: "I'll send it to you".
    nonisolated static let empty: Set<String> = ["the", "you", "your", "that", "this", "them", "they", "then", "later", "now", "just", "some", "stuff", "thing", "things", "something",
        "when", "after", "also", "and", "for", "him", "her", "with", "back", "too", "there", "lol", "lmao", "bro", "ngl", "tho", "one", "all", "ill", "will", "gonna", "going", "imma", "out", "over",
        "send", "bring", "make", "finish", "fix", "order", "buy", "pick", "drop", "email", "call", "print", "ask", "sign", "submit", "upload", "write", "set", "pay", "return", "mail", "book", "share", "edit",
        "get", "add", "help", "check", "give", "find", "tell", "grab", "text", "look", "see", "soon", "sometime", "right", "okay", "yeah", "from", "what", "how", "his", "its", "but", "not", "dude", "man"]
    nonisolated static let sending = #"\b(send|share|upload|show|photos?|pics?|pictures?|screenshots?|ss)\b"#

    /// A moment later than now. "I'll send it" in a live chat mostly happens right away, so without a moment more has to be clear.
    nonisolated static let later = #"\b(tomorrow|tmr|tmrw|tmmrw|tonight|tn|next (week|time|comp|class|month|meeting|practice|\w+day)|this (weekend|week|\w+day|afternoon|evening)|(on |by |before |til |until )?(mon|tues?|wednes|thurs?|fri|satur|sun)day|after (school|class|practice|work|break|dinner|lunch)|before (school|class|practice|bed|dinner|lunch)|(at|by|before|around) \d{1,2}(:\d\d)?|\d{1,2} ?(am|pm)|\d{1,2}:\d\d|in the morning|later today|over (the )?(break|weekend)|(january|february|march|april|may|june|july|august|september|october|november|december) \d{1,2})\b"#

    nonisolated static func plain(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
    }

    nonisolated static func has(_ pattern: String, _ text: String) -> Bool {
        plain(text).range(of: pattern, options: .regularExpression) != nil
    }

    /// Everyday things people say they'll do that nobody puts on a list.
    nonisolated static let smallTalk = #"\b(shower|sleep|nap|eat|(get|grab|make|order) (me |myself |some |a )*(food|snacks?|lunch|dinner|breakfast)|brb|ttyl|hop on|get on|log on|play|text (you|u)|talk to (you|u)|hit (you|u) up|call (you|u) back|go to bed)\b"#

    /// Getting something to eat or drink. Without a time that's now, not a job.
    nonisolated static let treat = #"\b(get|grab|make|order|buy)\b.*\b(popcorn|pizza|chips|candy|coffee|boba|tea|soda|water|drinks?|burgers?|fries|ice cream|cookies|takeout|snacks?)\b"#

    /// Choosing in a game: "ill pick the red team".
    nonisolated static let gameMove = #"\b(pick|choose|take|play|be|go)\b.*\b(team|side|character|goalie|defense|offense)\b"#

    // MARK: What others ask of Me

    /// Codes, deliveries, shops: short numbers and toll-free ones, not a person.
    nonisolated static func isMachine(_ convo: [ChatMessage]) -> Bool {
        let from = convo.filter { !$0.isFromMe }.map(\.sender)
        return !from.isEmpty && from.allSatisfy(isMachine(_:))
    }
    nonisolated static func isMachine(_ sender: String) -> Bool {
        sender.range(of: #"^\d{3,6}$|^\+?1?8(00|33|44|55|66|77|88)\d{7}$|^[A-Za-z][A-Za-z ]*$"#, options: .regularExpression) != nil
    }

    /// Ways to ask for work: a plain request, feedback on something, or an instruction.
    nonisolated static let wanting = #"\b(can|could|will|would) (you|u)\b|\b(you|u) (need|have|gotta|should)\b|\b(pls|plz|please|make sure|don'?t forget|remember to|need (you|u) to|let'?s|lets|should|shouldn'?t|needs? to|has to|must|what if)\b"#
    nonisolated static let instructing = #"^\W*(also |and |then |ok(ay)? |oh )*(make|add|fix|change|remove|send|bring|finish|update|create|design|write|move|put|turn|use|show|test|post|print|buy|order|email|call|submit|upload|edit|record|book|schedule|include|replace|redo|set|check|cut|shorten|trim|crop|swap|rename|delete|clean|draw|finalize|print out|pick up|drop off)\b"#
    /// What the sender has to do themselves: "i should finish my essay".
    nonisolated static let theirOwn = #"^\W*(also |and |but |so |ok(ay)? |oh |ugh )*i('?m| am)? (really |still |also |prob(ably)? )*(should|need to|have to|gotta|got to|must|supposed to)\b"#
    /// Seeing each other, or a move in a game.
    nonisolated static let hangout = #"\b(come (over|by|for|with|to|thru|through)|(lets?|let'?s) (go|hang|meet|get|eat|watch)|hang ?out|pull up|meet up|sleep ?over|(block|heal|attack|defend|shoot|guard|revive) (him|her|me|them|us))\b"#
    /// Me saying it's done.
    nonisolated static let didIt = #"\b(sent|done|did (it|that)|finished|fixed|already|just (did|made|added|changed))\b"#
    /// "jordan needs to bring the chairs": one bare word before it is a person. "the logo should", "choosing a color should" is a thing.
    nonisolated static let namedOne = #"^\W*(also |and |but |so )*(?!(you|u|it|that|this|we|there|what|let'?s|lets|logo|text|colors?|everything)\b)[\p{L}]+ (should|needs? to|has to|must|gotta)\b"#
    /// Asked straight out. Between two people that can only be for Me.
    nonisolated static let direct = #"^\W*(hey |yo |hi |also |and |then |ok(ay)? |oh )*((can|could|will|would) (you|u)|pls|plz|please)\b"#
    /// "You have to watch this": a tip, not work.
    nonisolated static let tip = #"\b(watch|listen to|see|try|hear|check out|look at)\b.*\b(videos?|shows?|movies?|songs?|memes?|tiktoks?|reels?|episodes?|series|this|face)\b|\b(you|u) (should|gotta|need to|have to) (really |totally )?(get|buy|wear|cop|have|go)\b"#
    /// Going on about other people: "teachers should…", "they need to…".
    nonisolated static let others = #"^\W*(also |and |but |so |ugh |honestly )*(they|he|she|people|everyone|everybody|teachers?|parents|schools?|my \w+)( \w+)? (should|shouldn'?t|needs? to|has to|have to|must|gotta)\b"#
    nonisolated static let refusing = #"^\W*(no|nah|nope|can'?t|i can'?t|i won'?t|not doing)\b"#

    /// Messages from others that might give Me work. `promised`: what Me already said yes to goes the usual way.
    nonisolated static func asks(in lines: [Line], promised: [Candidate]) -> [Int] {
        lines.indices.filter { i in !lines[i].fromMe && lines[i].isNew && split(lines, at: i).contains { wants($0.at, in: $0.lines, promised: promised) } }
    }

    /// A message with several lines or bullets is several things to look at. Each takes the message's place in turn.
    nonisolated static func split(_ lines: [Line], at i: Int) -> [(lines: [Line], at: Int)] {
        let parts = lines[i].text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard parts.count > 1 else { return [(lines, i)] }
        // The others are left out: the AI would mix them up.
        return parts.map { p in var all = lines; all[i].text = p; return (all, i) }
    }

    /// One id for each thing in a message; never the same as another message's.
    nonisolated static func askID(_ message: Int64, _ part: Int) -> Int64 { part == 0 ? message : -(message * 100 + Int64(min(part, 99))) }

    nonisolated static func judgeAsks(_ i: Int, in lines: [Line], with name: String) async throws -> [(part: Int, task: (title: String, due: DateComponents?))] {
        var out: [(part: Int, task: (title: String, due: DateComponents?))] = []
        for (n, p) in split(lines, at: i).enumerated() where wants(p.at, in: p.lines, promised: []) {
            if let r = try await judgeAsk(p.at, in: p.lines, with: name) { out.append((n, r)) }
        }
        return out
    }

    nonisolated static func wants(_ i: Int, in lines: [Line], promised: [Candidate]) -> Bool { passedOver(i, in: lines, promised: promised) == nil }

    /// Why a message isn't looked at any further, for the log. Nil: it might ask something.
    nonisolated static func passedOver(_ i: Int, in lines: [Line], promised: [Candidate]) -> String? {
        let group = Set(lines.filter { !$0.fromMe }.map(\.who)).count > 1
        let m = lines[i]
            guard !m.fromMe, m.isNew, has(wanting, m.text) || has(instructing, m.text), m.text.split(separator: " ").count >= 4,
                  words(m.text).subtracting(empty).count >= 2, !has(rightNow, m.text), !has(smallTalk, m.text), !has(treat, m.text),
                  !has(offering, m.text) || has(askingMe, m.text), !has(remindMe, m.text), !has(theirOwn, m.text), !has(tip, m.text), !has(hangout, m.text), !has(others, m.text) else { return "not a request" }
            guard !promised.contains(where: { $0.asked.contains(m.text) }) else { return "promised" }
            // In a group it's only for Me when Me is part of that talk.
            if group {
                let near = lines[max(0, i - 8)...min(lines.count - 1, i + 8)]
                guard near.contains(where: { $0.fromMe && abs($0.date.timeIntervalSince(m.date)) < 2 * 3600 }) else { return "group, not my talk" }
            }
            if let answer = lines[(i + 1)...].prefix(4).first(where: \.fromMe), has(refusing, answer.text) { return "I said no" }
            if lines[(i + 1)...].prefix(8).contains(where: { $0.fromMe && (has(didIt, $0.text) || $0.hasFile && has(sending, m.text)) }) { return "I said it's done" }
            return nil
    }

    /// The AI's look at one of those, then the checks in code. Nil means nothing to suggest.
    nonisolated static func judgeAsk(_ i: Int, in lines: [Line], with name: String) async throws -> (title: String, due: DateComponents?)? {
        let r = try await Brain.checkRequest(conversation: transcript(lines, marking: i, with: name))
        let raw = r.title.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let title = raw.prefix(1).uppercased() + raw.dropFirst()
        var why: String?
        // The AI mixes up who writes and who reads. What the sender does themselves was already left out in code.
        let two = Set(lines.filter { !$0.fromMe }.map(\.who)).count == 1
        let mine = r.who == .me || (two && (r.who == .sender || has(direct, lines[i].text) || r.who == .otherPerson && !has(namedOne, lines[i].text)))
        if !mine { why = "\(r.who.rawValue)'s job" }
        else if r.kind != .errand, r.kind != .work { why = "it's \(r.kind.rawValue)" }
        else if r.alreadyHandled, i < lines.count - 1 { why = "already handled" }
        else { why = problem(withTitle: title, source: lines[i].text, people: lines.map(\.who) + [name], asked: true) }
        if why == nil, has(hangout + #"|^come\b|\bin mind\b"#, title) || has(smallTalk, title) { why = "not work" }
        let due = parseDue(lines[i].text, now: lines[i].date)
        if why == nil, let due, let at = Calendar.current.date(from: due), at < Calendar.current.startOfDay(for: Date()) { why = "already past" }
        Log.info("[ask] \(why.map { "dropped (\($0))" } ?? "suggesting"): \(title)")
        return why == nil ? (title, due) : nil
    }

    /// The part of Me's message that is the promise: "finish the poster by friday and ill check it" → "ill check it".
    /// A short lead-in like "tomorrow" stays, since it says when.
    nonisolated static func promised(in text: String) -> String {
        let t = plain(text)
        guard let r = t.range(of: promise, options: .regularExpression) else { return t }
        return t[..<r.lowerBound].split(separator: " ").count <= 3 ? t : String(t[r.lowerBound...])
    }

    nonisolated static let askedForReminder = "Me asked to be reminded"

    struct Candidate: Equatable {
        let index: Int          // Me's message
        let asked: String       // what the other person asked, when Me only said yes
        let why: String
        var next = ""           // Me's next bubble, when that one says when
        var timed = true
    }

    /// Why one of my messages isn't a job, for the log.
    enum Skip: String, Error {
        case nothing = "no promise or yes", unsure = "unsure or a no", forOthers = "for someone else", smallTalk = "small talk"
        case rightNow = "right away", vague = "no time and not clear what", noAsk = "a yes to nothing asked"
    }

    nonisolated static func candidates(in lines: [Line]) -> [Candidate] { look(at: lines).found }

    /// The new messages from Me that might put a job on Me, and why the others don't. Nothing Me tells others to do
    /// gets through, and neither does anything the other person offered to do themselves.
    nonisolated static func look(at lines: [Line]) -> (found: [Candidate], skipped: [Skip: Int]) {
        var found: [Candidate] = [], skipped: [Skip: Int] = [:]
        for i in lines.indices where lines[i].fromMe && lines[i].isNew {
            switch sort(i, in: lines) {
            case .success(let c): found.append(c)
            case .failure(let s): skipped[s, default: 0] += 1
            }
        }
        return (found, skipped)
    }

    nonisolated static func sort(_ i: Int, in lines: [Line]) -> Result<Candidate, Skip> {
        let m = lines[i]
        if has(remindMe, m.text) { return .success(Candidate(index: i, asked: "", why: askedForReminder)) }
        guard has(promise, m.text) || has(yes, m.text) else { return .failure(.nothing) }
        guard !has(backingOut, m.text) else { return .failure(.unsure) }
        guard !has(telling, m.text) else { return .failure(.forOthers) }
        // The other person's messages right before this one. A bubble of mine in between ("yo") doesn't hide them, an answer does.
        var before: [Line] = [], j = i - 1, mine = 0
        while j >= 0, before.count < 3 {
            if lines[j].fromMe {
                mine += 1
                guard before.isEmpty, mine <= 2, !has(yes, lines[j].text), !has(promise, lines[j].text), !has(backingOut, lines[j].text) else { break }
            } else { before.insert(lines[j], at: 0) }
            j -= 1
        }
        let theirs = before.map(\.text).joined(separator: "\n")
        // "I'll send it" … "tomorrow": two bubbles, one sentence.
        var next = ""
        if i + 1 < lines.count, lines[i + 1].fromMe, lines[i + 1].date.timeIntervalSince(m.date) < 120,
           lines[i + 1].text.split(separator: " ").count <= 6, has(later, lines[i + 1].text), !has(promise, lines[i + 1].text), !has(asking, lines[i + 1].text) { next = lines[i + 1].text }
        if has(promise, m.text) {
            // "I'll bring it" can answer "can you bring it tomorrow?", so their time counts, if they asked.
            let said = promised(in: m.text)
            guard !has(smallTalk, said) else { return .failure(.smallTalk) }
            if has(later, said) || !next.isEmpty || (has(asking, theirs) && has(later, theirs)) {
                return .success(Candidate(index: i, asked: theirs, why: "Me promised", next: next))
            }
            // No time: it has to be a real job, and clear what it is.
            guard !has(rightNow, m.text), !has(#"\b(lemme|let me)\b"#, said) else { return .failure(.rightNow) }
            guard !(has(treat, said) || has(gameMove, said)) || has(askingMe, theirs) else { return .failure(.smallTalk) }
            let clear = has(job, said) && !words(said).subtracting(empty).isEmpty
            // "Yeah I will" is as clear as what they asked.
            guard clear || (has(askingMe, theirs) && has(job, theirs) && !has(rightNow, theirs)) else { return .failure(.vague) }
            return .success(Candidate(index: i, asked: theirs, why: "Me promised", timed: false))
        }
        guard let ask = before.last(where: { has(asking, $0.text) }), !has(promise, ask.text), !has(remindMe, ask.text),
              !has(offering, ask.text) || has(askingMe, ask.text) else { return .failure(.noAsk) }
        if has(later, theirs) || has(later, m.text) || !next.isEmpty { return .success(Candidate(index: i, asked: theirs, why: "Me said yes", next: next)) }
        guard !has(rightNow, theirs), !has(rightNow, m.text) else { return .failure(.rightNow) }
        guard has(askingMe, ask.text), has(job, ask.text), !words(ask.text).subtracting(empty).isEmpty else { return .failure(.vague) }
        return .success(Candidate(index: i, asked: theirs, why: "Me said yes", timed: false))
    }

    /// "I'll send you the photo", and then you sent one.
    nonisolated static func alreadySent(_ c: Candidate, in lines: [Line]) -> Bool {
        guard has(sending, lines[c.index].text + "\n" + c.asked) else { return false }
        return lines[(c.index + 1)...].contains { $0.fromMe && $0.hasFile && $0.date.timeIntervalSince(lines[c.index].date) < 86400 }
    }

    /// The conversation up to the marked message plus what came after it, for the check.
    nonisolated static func transcript(_ lines: [Line], marking index: Int, with name: String, knows: [Known] = []) -> String {
        let f = DateFormatter()
        f.dateFormat = "EEE h:mm a"
        let shown = lines.indices.filter { $0 >= index - 6 && $0 <= index + 8 }
        return "Conversation between Me and \(name):\n" + shown.map {
            "\($0 == index ? ">>> " : "")[\(f.string(from: lines[$0].date))] \(lines[$0].who): \(lines[$0].text.prefix(300))"
        }.joined(separator: "\n") + (knows.isEmpty ? "" : "\n\nWhat is known about the people and things in it. This is only to understand the messages; it is never a job by itself:\n" + knows.map { "- \($0.about)" }.joined(separator: "\n"))
    }

    /// Why a title can't be used, or nil if it's fine.
    nonisolated static func problem(withTitle title: String, source: String, people: [String], asked: Bool = false) -> String? {
        guard (2...12).contains(title.split(separator: " ").count) else { return "bad length" }
        if has(#"\b(me|i|nothing|none)\b"#, title) { return "written about Me" }
        // "Be there", "Ensure Sam…", "Remind Sam…": orders to someone, or too vague to act on.
        // A change someone wants may well start with "Keep".
        if !asked, has(#"^(be|ensure|make sure|wait|come|remember|stay|keep|try|reply|respond|agree|confirm|know|see)\b"#, title) { return "vague or an order" }
        if has(#"^(remind|tell|let)\b"#, title), !has(#"\b(remind|tell|let)\b"#, source) { return "turned into an order" }
        // Every real reminder reuses words from the messages; made-up ones don't.
        let names = Set(people.flatMap { words($0) })
        let key = words(title).subtracting(names).subtracting(["the", "for", "and", "with", "from", "that", "this", "about"])
        let said = words(source)
        let found = key.filter { w in said.contains { $0.prefix(4) == w.prefix(4) } }
        return key.isEmpty || found.count * 2 < key.count ? "not what the messages say" : nil
    }

    // MARK: Other chat apps (screen text)

    /// Screen text from other chat apps feeds what Tether knows about you, but never makes reminders:
    /// read off the screen, it can't tell who wrote which message.
    func considerScreen(app: String, bundleID: String?, text: String) {
        let isChatApp = bundleID.map { Self.chatApps.contains($0) } ?? false
        let site = model?.currentURL ?? ""
        let isChatSite = Self.chatSites.contains { site.contains($0) }
        guard isChatApp || isChatSite else { return }
        let key = isChatApp ? app : site
        let hash = text.hashValue
        if let seen = screenSeen[key], seen.hash == hash || Date().timeIntervalSince(seen.at) < 120 { return }
        screenSeen[key] = (hash, Date())
        model?.memory.observe("Chat on screen in \(app):\n\(text.prefix(500))")
    }

    // MARK: Shared

    /// `--diag`: how the newest messages would be sorted. Numbers only, no AI, nothing added.
    func diagnose() async {
        let recent = messages.page(after: max(0, lastRowID - 400)).messages
        let byChat = Dictionary(grouping: recent, by: \.chatID)
        Log.info("[diag] \(recent.count) of the last 400 messages decoded with text, in \(byChat.count) chats")
        for convo in byChat.values { let l = Self.look(at: lines(convo, with: chatName(convo)) { _ in true }); Self.logLook(l.found.count, l.skipped) }
        Log.info("[diag] done")
    }

    /// The AI's look at one candidate, then the checks in code. Nil means no reminder.
    /// `past`: looking back, so a time that has gone by is fine.
    nonisolated static func judge(_ c: Candidate, in lines: [Line], with name: String, knows: [Known] = [], past: Bool = false) async throws -> (title: String, due: DateComponents?)? {
        if !c.timed, alreadySent(c, in: lines) { Log.info("[remind] dropped (already sent) — \(c.why)"); return nil }
        let r = try await Brain.check(conversation: transcript(lines, marking: c.index, with: name, knows: knows))
        let raw = r.title.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let title = raw.prefix(1).uppercased() + raw.dropFirst()
        let mine = lines[c.index]
        let said = c.asked + "\n" + mine.text + "\n" + c.next
        var why: String?
        if r.who != .me, c.why != askedForReminder { why = "\(r.who.rawValue)'s job" }
        else if !r.worthReminder, c.why != askedForReminder { why = "not worth a reminder" }
        // It can only be done or called off by something said after it.
        else if r.alreadyHandled, c.index < lines.count - 1 { why = "already handled" }
        else { why = problem(withTitle: title, source: said, people: lines.map(\.who) + [name] + knows.map(\.name)) }
        // The date comes from the messages themselves, never from the AI.
        let due = parseDue(mine.text, now: mine.date) ?? parseDue(c.next, now: mine.date) ?? parseDue(c.asked, now: mine.date)
        if why == nil, !past, let due, let at = Calendar.current.date(from: due) {
            if due.hour != nil ? at < Date().addingTimeInterval(600) : at < Calendar.current.startOfDay(for: Date()) { why = "due right now or already past" }
        }
        if why == nil, !c.timed {
            let kind = try await Brain.checkPromise(conversation: transcript(lines, marking: c.index, with: name)).kind
            if kind != .errand, kind != .work { why = "no time, and it's \(kind.rawValue)" }
        }
        Log.info("[remind] \(why.map { "dropped (\($0))" } ?? "keeping") — \(c.why)\(c.timed ? "" : ", no time"): \(title)")
        return why == nil ? (title, due) : nil
    }

    /// How the notes of every reminder Tether made begin. One without it was made by hand and is never changed.
    nonisolated static let madeNote = "Added by Tether from "

    @discardableResult
    func add(title: String, due: DateComponents?, source: String) -> Bool {
        guard hasReminderAccess else {
            model?.event("Found “\(title)” but Tether has no Reminders access")
            model?.askOnceADay("reminders", title: "I heard a promise", message: "“\(title)”. I can write it down if you turn on Reminders.", yes: "Turn on Reminders") { $0.requestReminders() }
            return false
        }
        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        reminder.notes = Self.madeNote + source
        reminder.calendar = store.defaultCalendarForNewReminders()
        if let due {
            reminder.dueDateComponents = due
            if due.hour != nil, let date = Calendar.current.date(from: due), date > Date() {
                reminder.addAlarm(EKAlarm(absoluteDate: date))
            }
        }
        do {
            try store.save(reminder, commit: true)
            recentTitles.append(title)
            recentTitles = Array(recentTitles.suffix(50))
            UserDefaults.standard.set(recentTitles, forKey: "recentReminderTitles")
            model?.missed.wrote(title)
            model?.reminderAdded(title: title, due: due.flatMap { Calendar.current.date(from: $0) }, hasTime: due?.hour != nil, source: source)
            return true
        } catch {
            model?.event("Couldn't save reminder: \(error.localizedDescription)")
            return false
        }
    }

    /// The tutorial's pretend promise: goes in your Reminders for a moment, and teaches Tether nothing.
    func addPractice(title: String) -> String? {
        guard hasReminderAccess else { return nil }
        let r = EKReminder(eventStore: store)
        r.title = title
        r.notes = Self.practiceNote
        r.calendar = store.defaultCalendarForNewReminders()
        r.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day], from: Date().addingTimeInterval(86400))
        do { try store.save(r, commit: true); return r.calendarItemIdentifier } catch { Log.error("Practice reminder: \(error)"); return nil }
    }
    nonisolated static let practiceNote = "Practice reminder from Tether"

    /// Only ever takes out the practice one.
    func removePractice(_ id: String) -> Bool {
        guard hasReminderAccess else { return false }
        guard let r = store.calendarItem(withIdentifier: id) as? EKReminder, r.notes == Self.practiceNote else { return true }
        do { try store.remove(r, commit: true); return true } catch { return false }
    }

    func isDuplicate(_ title: String) -> Bool { Self.overlaps(title, recentTitles) }

    nonisolated static func overlaps(_ title: String, _ titles: [String]) -> Bool {
        let words = words(title)
        return titles.contains { old in
            let o = Self.words(old)
            let overlap = Double(words.intersection(o).count) / Double(max(1, words.union(o).count))
            return overlap >= 0.5
        }
    }

    /// Raw phone numbers and emails make bad reminder titles; group names and real names pass through.
    nonisolated static func displayName(_ handle: String) -> String {
        let h = handle.trimmingCharacters(in: .whitespaces)
        if h.isEmpty || h.contains("@") || h.range(of: #"^[+\d\s()\-]{7,}$"#, options: .regularExpression) != nil
            || h.hasPrefix("chat") { return "Friend" }
        return h
    }

    nonisolated static func link(in text: String) -> URL? {
        let d = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        guard let url = d?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))?.url,
              ["http", "https"].contains(url.scheme ?? "") else { return nil }
        return url
    }

    nonisolated static func words(_ s: String) -> Set<String> {
        Set(s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count > 2 })
    }

    /// "tomorrow at 5pm" → date components. Date-only phrases ("Friday") become all-day reminders.
    nonisolated static func parseDue(_ phrase: String, now: Date = Date()) -> DateComponents? {
        let p = plain(phrase).replacingOccurrences(of: #"\b(tmr|tmrw|tmmrw)\b"#, with: "tomorrow", options: .regularExpression)
            .replacingOccurrences(of: #"\btn\b"#, with: "tonight", options: .regularExpression)
            // The date reader skips a bare "at 6". With no am/pm, people mean the afternoon or evening.
            .replacingOccurrences(of: #"\b(at|by|before|around) (1[0-2]|[1-9])(:\d\d)?(?! ?(am|pm)|[\d:]| (days|hours|min|people))\b"#,
                                  with: phrase.lowercased().contains("morning") ? "at $2$3 am" : "at $2$3 pm", options: .regularExpression)
            // …and reads "before 5 pm tomorrow" as right now.
            .replacingOccurrences(of: #"\b(by|before|around) (?=\d)"#, with: "at ", options: .regularExpression)
        guard has(later, p), let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) else { return nil }
        guard let match = detector.firstMatch(in: p, range: NSRange(p.startIndex..., in: p)), let date = match.date,
              let r = Range(match.range, in: p) else { return nil }
        let text = String(p[r])
        let cal = Calendar.current
        let hasTime = text.range(of: #"\d|noon|midnight|morning|afternoon|evening|tonight"#, options: .regularExpression) != nil
        let fields: Set<Calendar.Component> = hasTime ? [.year, .month, .day, .hour, .minute] : [.year, .month, .day]
        return cal.dateComponents(fields, from: asOf(now, date, said: text))
    }

    /// The date reader always counts from today. "Tomorrow" in a message from Friday is Saturday, whenever Tether reads it.
    nonisolated static func asOf(_ sent: Date, _ date: Date, said text: String, today: Date = Date(), calendar cal: Calendar = .current) -> Date {
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: sent), to: cal.startOfDay(for: today)).day ?? 0
        guard days != 0, !has(#"\b(january|february|march|april|may|june|july|august|september|october|november|december|jan|feb|mar|apr|jun|jul|aug|sept?|oct|nov|dec)\b|\d/\d"#, text) else { return date }
        guard has(#"\b(mon|tues?|wednes|thurs?|fri|satur|sun)day\b"#, text) else { return cal.date(byAdding: .day, value: -days, to: date) ?? date }
        // A weekday: the first one after the message.
        let t = cal.dateComponents([.hour, .minute, .weekday], from: date)
        return cal.nextDate(after: cal.startOfDay(for: sent).addingTimeInterval(86400 - 1), matching: t, matchingPolicy: .nextTime) ?? date
    }
}
