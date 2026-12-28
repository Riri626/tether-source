import AppKit

/// Knows what you're working on a few seconds after a switch, and nudges you when you drift.
///
/// Pipeline per context change (app / cleaned-up title / site):
/// 1. Instant: the menu shows the new screen; utilities are neutral by rule.
/// 2. After 0.8 s on it: read the window's text on this Mac, then judge it from what it says.
///    If the window can't be read, Tether stays quiet instead of guessing from the title.
/// 3. The same window is read again every few minutes, since its content changes while its title doesn't.
/// Nudges: only after 30 s on a distraction, at least 5 minutes apart, at most 2 per drift.
@MainActor
final class FocusEngine {
    struct Entry {
        var snapshot: ActivitySnapshot
        var start: Date
        var end: Date
        var activity: String?
        var call: FocusCall?
        /// What the work on this screen was about, when it was work.
        var topic: String?
    }

    weak var model: AppModel?

    private(set) var timeline: [Entry] = []
    private(set) var mainTask: String?
    private var verdictCache: [String: (call: FocusCall, task: String?, at: Date)] = [:]
    private var dwellTask: Task<Void, Never>?
    private var judging = false
    private var pendingJudge = false
    private var tickTimer: Timer?
    private var lastNudgeAt: Date?
    private var nudgedThisDrift = false
    private(set) var lastOnTask: ActivitySnapshot?
    private var nudgeIndex = 0
    private var establishedUntil: Date?
    private var awaySince: Date?
    /// When you sat down: launch, or the last time you came back after 5+ minutes away.
    private(set) var sessionStart = Date()
    private var lastTick = Date()
    /// How long you've been here without a real break; nil while you're away or just back from sleep.
    var sitting: TimeInterval? {
        Self.sitting(now: Date(), since: sessionStart, lastTick: lastTick, away: awaySince != nil, idle: ActivityMonitor.idleSeconds, reset: awayReset)
    }
    nonisolated static func sitting(now: Date, since: Date, lastTick: Date, away: Bool, idle: TimeInterval, reset: TimeInterval) -> TimeInterval? {
        // A long gap between ticks means the Mac slept, even if this runs before the next tick notices.
        guard !away, idle < 60, now.timeIntervalSince(lastTick) < reset else { return nil }
        return now.timeIntervalSince(since)
    }
    private var nudgesThisDrift = 0
    /// Double-check results per screen: true = really a distraction, false = part of the work.
    private var nudgeChecks: [String: (distraction: Bool, at: Date)] = [:]
    private var checkingNudge = false
    /// On a break until then: no nudges and no focus time. Cleared by the first tick after it ends.
    private(set) var snoozedUntil: Date?
    var onBreak: Bool { snoozedUntil.map { Date() < $0 } ?? false }
    /// Names you gave to things Tether can't tell apart later (a new file without a name). Until you're away.
    private var nowNames: [String: String] = [:]
    /// Which side of its project each AI session is on, until you're away.
    private var sides: [String: SessionName.Side] = [:]
    /// Sessions named after a whole project, so "Tether site numbers" is known to be Tether too.
    private lazy var projects: [String] = store?.stringArray(forKey: "sessionProjects") ?? []
    /// When you opened another AI session. Work before that can't win the task back.
    private var jumpedAt: Date?

    /// The task you named on a nudge, and since when. Work before that can't win the task back.
    private var switched: (name: String, at: Date)?
    private var judgeTask: Task<Void, Never>?, confirmTask: Task<Void, Never>?
    private var confirmRun = 0
    /// Your break ended while you were still away.
    private var awayOnBreak = false
    /// Nil while testing: nothing is saved.
    private let store: UserDefaults?

    init(store: UserDefaults? = AppModel.isTest ? nil : .standard) {
        self.store = store
    }

    let dwellSeconds: TimeInterval = 0.8
    let renudgeSeconds: TimeInterval = 300
    let maxNudgesPerDrift = 2
    /// A quick reply or glance isn't drifting.
    let settleSeconds: TimeInterval = 30
    let establishedSeconds: TimeInterval = 60
    let cacheTTL: TimeInterval = 180
    /// Gone this long (idle or locked) and your old task no longer counts: Tether starts fresh.
    let awayReset: TimeInterval = 300

    // MARK: Rules

    /// Utilities are always neutral; the small model doesn't follow that rule reliably.
    static let neutralApps: Set<String> = [
        "com.apple.systempreferences", "com.apple.finder", "com.apple.ActivityMonitor", "com.apple.Passwords",
        "com.apple.loginwindow", "com.apple.SecurityAgent", "com.apple.Spotlight", "com.apple.controlcenter",
        "com.apple.calculator", "com.apple.Preview.QuickLook", "com.apple.dock", "com.apple.notificationcenterui",
        "com.spotify.client", "com.apple.Music", "com.apple.mail", "com.apple.iCal", "com.apple.CoreLocationAgent",
    ]
    /// Music in a browser is background, not a distraction.
    static let neutralSites = ["open.spotify.com", "music.apple.com", "soundcloud.com", "music.youtube.com"]
    /// Used only when the model says neutral: these are distractions unless the model saw they're study.
    nonisolated static let distractionApps: Set<String> = [
        "com.apple.MobileSMS", "com.hnc.Discord", "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram",
        "com.valvesoftware.steam", "com.apple.TV", "com.apple.FaceTime", "com.apple.Chess",
    ]
    nonisolated static let distractionSites = [
        "youtube.com", "tiktok.com", "instagram.com", "netflix.com", "twitch.tv", "reddit.com", "x.com",
        "twitter.com", "facebook.com", "hulu.com", "disneyplus.com", "max.com", "primevideo.com", "espn.com",
        "snapchat.com", "roblox.com", "pinterest.com", "amazon.com", "ebay.com", "poki.com", "crazygames.com",
    ]
    static let browsers = Browser.chromium.union(Browser.safari)

    nonisolated static func isDistraction(_ snap: ActivitySnapshot) -> Bool {
        if let b = snap.bundleID, distractionApps.contains(b) { return true }
        guard let host = snap.url.flatMap({ URL(string: $0)?.host() })?.lowercased() else { return false }
        return distractionSites.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    // MARK: Lifecycle

    func start() {
        // Names from before site titles were left out may be one: start fresh, once.
        if store?.bool(forKey: "noSiteTitles") != true {
            store?.removeObject(forKey: "mainTask")
            store?.set(true, forKey: "noSiteTitles")
        }
        if let saved = store?.string(forKey: "mainTask"),
           let at = store?.object(forKey: "mainTaskAt") as? Date, Date().timeIntervalSince(at) < 600 {
            mainTask = saved
            if Date().timeIntervalSince(at) < 600 { establishedUntil = Date().addingTimeInterval(600) }
            Log.info("[start] resuming task: \(saved)")
        }
        model?.focusUpdate(task: mainTask, activity: nil, call: nil)
        Task { await ScreenJudge.shared.prewarm() }
        sessionStart = Date(); lastTick = Date()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func stop() {
        tickTimer?.invalidate(); tickTimer = nil
        dwellTask?.cancel(); dwellTask = nil
        // A look that's under way stops too: paused means paused.
        judgeTask?.cancel(); judgeTask = nil; judging = false; pendingJudge = false
        confirmTask?.cancel(); confirmTask = nil; confirmRun += 1; checkingNudge = false
        nudgedThisDrift = false
    }

    // MARK: Inputs

    func contextChanged(to snap: ActivitySnapshot) {
        let now = Date()
        model?.screenProblem = nil   // that was about the window before
        if snap.bundleID == "com.apple.loginwindow" || snap.bundleID == "com.apple.ScreenSaver.Engine" {
            if awaySince == nil { awaySince = now }       // screen locked: you're away
        } else if let since = awaySince, ActivityMonitor.idleSeconds < 60 {   // a window changing by itself isn't you coming back
            awaySince = nil
            if now.timeIntervalSince(since) >= awayReset { startFresh(awayFor: now.timeIntervalSince(since)) }
        }
        if var last = timeline.popLast() {
            last.end = now
            timeline.append(last)
        }
        timeline.append(Entry(snapshot: snap, start: now, end: now))
        if timeline.count > 80 { timeline.removeFirst(timeline.count - 80) }
        Log.info("[ctx] \(snap.oneLine)")
        model?.showScreen(snap)

        dwellTask?.cancel()
        let key = snap.contextKey
        dwellTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(self?.dwellSeconds ?? 0.8))
            guard !Task.isCancelled, let self, self.timeline.last?.snapshot.contextKey == key else { return }
            // An AI session says what it is in its title, so there's nothing to wait for.
            self.showSession(snap)
            self.requestJudge()
        }
    }

    // MARK: AI sessions

    private func showSession(_ snap: ActivitySnapshot) {
        guard !snap.isPrivate, let name = sessionName(snap) else { return }
        apply(call: .onTask, task: name, to: snap, source: "session")
    }


    private func subject(_ snap: ActivitySnapshot) -> SessionName.Subject? {
        Self.aiChatTopic(snap).map { SessionName.subject($0, projects: (model?.memory.projectNames ?? []) + projects) }
    }

    private func remember(_ project: String) {
        guard !projects.contains(project) else { return }
        projects = Array(([project] + projects).prefix(40))
        store?.set(projects, forKey: "sessionProjects")
    }

    private func sessionName(_ snap: ActivitySnapshot) -> String? {
        subject(snap).map { SessionName.joined($0.name, $0.isProject ? sides[snap.contextKey]?.area : nil) }
    }

    /// Opening another session is a new task right away, and so is another side of the same project.
    /// Coming from anything else it takes the usual 45 seconds: a quick question to an AI isn't a new task.
    private func jump(to task: String, from snap: ActivitySnapshot) {
        guard SessionName.isSession(snap), let was = mainTask, task != was,
              Self.jumps(to: task, from: was, wasSession: timeline.contains { $0.topic == was && SessionName.isSession($0.snapshot) },
                         yours: switched?.name == was || DocNames.shared.list.contains { $0.name == was } || nowNames.values.contains(was)) else { return }
        Log.info("[task] now working on: \(task) (was \(was), another session)")
        mainTask = task; jumpedAt = Date(); switched = nil
        nudgeChecks.removeAll()   // they were about the task before
    }

    nonisolated static func jumps(to task: String, from was: String, wasSession: Bool, yours: Bool) -> Bool {
        wasSession || (!yours && (isGrounded(was, in: task) || isGrounded(task, in: was)))
    }

    // MARK: Answers on a nudge

    /// You came back and answered before Tether noticed: the time you were gone isn't work.
    func noticeReturn() {
        let gone = awaySince ?? (Date().timeIntervalSince(lastTick) >= awayReset ? lastTick : nil)
        guard let gone, tickTimer != nil else { return }
        awaySince = nil; lastTick = Date()
        if Date().timeIntervalSince(gone) >= awayReset { sessionStart = Date() }
    }

    /// The task this page belongs to, while that's the task you're on. For any other task it's judged as usual.
    func linked(_ page: ActivitySnapshot) -> String? {
        guard let mainTask, PageLinks.shared.tasks(for: page).contains(where: { $0.lowercased() == mainTask.lowercased() }) else { return nil }
        return mainTask
    }

    /// Your answer on a nudge: this page is for `task`, from when you drifted to it. With `switching` that's also what you're on now.
    /// Never touches the names of other pages. Returns whether it's remembered for next time.
    func link(_ page: ActivitySnapshot, to task: String, switching: Bool = false, now: Date = Date()) -> Bool {
        let kept = PageLinks.shared.add(task, to: page), key = Self.dayKey(page)
        if switching {
            mainTask = task; switched = (task, now); jumpedAt = nil
            establishedUntil = now.addingTimeInterval(600)
            nudgeChecks.removeAll()   // they were about the task before
            store?.set(task, forKey: "mainTask"); store?.set(now, forKey: "mainTaskAt")
        }
        let current = linked(page) != nil
        var found: TimeInterval = 0
        for i in sinceDrift(page) {
            let e = timeline[i]
            // Breaks don't count.
            found += model?.day.fill(task, key: key, from: max(e.start, sessionStart), to: i == timeline.count - 1 ? now : e.end) ?? 0
            if current { timeline[i].call = .onTask; timeline[i].topic = task }
        }
        if found > 0 { model?.focusTick(onTask: true, seconds: found) }
        if current {
            if let last = timeline.last, Self.dayKey(last.snapshot) == key { lastOnTask = page }
            nudgedThisDrift = false; nudgesThisDrift = 0
        }
        model?.focusUpdate(task: mainTask, activity: nil, call: timeline.last?.call)
        return kept
    }

    /// Your visits to this page since you last worked on something else.
    private func sinceDrift(_ page: ActivitySnapshot) -> [Int] {
        let key = Self.dayKey(page)
        guard let last = timeline.lastIndex(where: { Self.dayKey($0.snapshot) == key }) else { return [] }
        let from = timeline[..<last].lastIndex { $0.call == .onTask && Self.dayKey($0.snapshot) != key }.map { $0 + 1 } ?? 0
        return (from...last).filter { Self.dayKey(timeline[$0].snapshot) == key }
    }

    /// Everything an answer on a nudge can change, for its Undo.
    struct Before {
        fileprivate let page: ActivitySnapshot
        fileprivate let links: PageLinks.Saved
        fileprivate let entries: [Entry]
        fileprivate let task: String?, switched: (name: String, at: Date)?, established: Date?, lastOnTask: ActivitySnapshot?
        fileprivate let nudged: Bool, nudges: Int, checks: [String: (distraction: Bool, at: Date)]
        fileprivate let day: DayLog?
        fileprivate let savedTask: Any?, savedAt: Any?
    }

    func before(_ page: ActivitySnapshot) -> Before {
        Before(page: page, links: PageLinks.shared.saved(page), entries: timeline, task: mainTask, switched: switched, established: establishedUntil, lastOnTask: lastOnTask,
               nudged: nudgedThisDrift, nudges: nudgesThisDrift, checks: nudgeChecks, day: model?.day.log,
               savedTask: store?.object(forKey: "mainTask"), savedAt: store?.object(forKey: "mainTaskAt"))
    }

    /// Puts back what the answer changed and leaves alone what you did after it.
    func undo(_ b: Before, task: String) {
        let key = Self.dayKey(b.page)
        PageLinks.shared.putBack(b.links, for: b.page)
        nudgeChecks.merge(b.checks) { newer, _ in newer }
        let was = b.entries.last { Self.dayKey($0.snapshot) == key }?.call
        for i in timeline.indices where Self.dayKey(timeline[i].snapshot) == key {
            let old = b.entries.first { $0.start == timeline[i].start }
            timeline[i].call = old == nil ? was : old?.call; timeline[i].topic = old?.topic
        }
        if mainTask == task, b.task != task {
            mainTask = b.task; switched = b.switched; establishedUntil = b.established
            store?.set(b.savedTask, forKey: "mainTask"); store?.set(b.savedAt, forKey: "mainTaskAt")
        }
        if lastOnTask.map(Self.dayKey) == key { lastOnTask = b.lastOnTask }
        nudgedThisDrift = b.nudged; nudgesThisDrift = b.nudges
        if let day = b.day, let gone = model?.day.putBack(key: key, from: day), gone != 0 { model?.focusTick(onTask: true, seconds: -gone) }
        Log.info("[undo] \(b.page.appName) isn't for \(task)")
        model?.focusUpdate(task: mainTask, activity: nil, call: timeline.last?.call)
    }

    /// Undone in Settings: judged with fresh eyes next time.
    func forgetLink(_ l: PageLink) {
        PageLinks.shared.remove(l)
        for i in timeline.indices where Self.dayKey(timeline[i].snapshot) == l.key { timeline[i].topic = nil }
    }

    /// For tests: a made-up afternoon.
    func pretend(_ entries: [Entry], task: String?) {
        timeline = entries; mainTask = task; switched = nil; sessionStart = entries.first?.start ?? Date(); nudgedThisDrift = true; nudgesThisDrift = 1
        lastOnTask = entries.last { $0.call == .onTask }?.snapshot
    }

    // MARK: Breaks

    func startBreak(until: Date) {
        snoozedUntil = until
        nudgedThisDrift = false; nudgesThisDrift = 0
    }

    /// `look`: false when Tether is being paused, which mustn't end in a nudge.
    func endBreak(look: Bool = true) {
        guard snoozedUntil != nil else { return }
        snoozedUntil = nil
        sessionStart = Date()   // that was your break
        if awaySince != nil { awayOnBreak = true; return }   // nobody there to nudge
        guard look else { return }
        // Still on something else when it's over: the usual second look, then a nudge.
        if let last = timeline.last, last.call == .offTask { apply(call: .offTask, task: nil, to: last.snapshot, source: "break over") }
    }

    // MARK: “Not right?”

    /// What “Working on” is about: the last thing you worked in, never Tether itself.
    var subject: ActivitySnapshot? {
        let own = Bundle.main.bundleIdentifier
        let others = timeline.reversed().filter { $0.snapshot.bundleID != own }
        return (others.first { $0.call == .onTask } ?? others.first { !Self.neutralApps.contains($0.snapshot.bundleID ?? "") })?.snapshot
    }

    static func dayKey(_ snap: ActivitySnapshot) -> String { DocNames.key(snap) ?? snap.contextKey }

    private func yourName(for snap: ActivitySnapshot) -> String? { DocNames.shared.name(for: snap) ?? nowNames[snap.contextKey] }

    /// You said what this really is. Returns whether it can be remembered for next time.
    @discardableResult
    func correct(to name: String) -> Bool {
        let was = mainTask
        var kept = false
        if let snap = subject {
            kept = DocNames.shared.set(name, for: snap)
            if !kept { nowNames[snap.contextKey] = name }
            let key = Self.dayKey(snap)
            for i in timeline.indices {
                if Self.dayKey(timeline[i].snapshot) == key { timeline[i].call = .onTask; timeline[i].topic = name }
                // The wrong name doesn't get to win again on the time it already has.
                else if timeline[i].topic == was { timeline[i].topic = nil }
            }
            verdictCache[snap.contextKey] = (.onTask, name, Date())
            model?.day.rename(key: key, to: name)
            lastOnTask = snap
        }
        mainTask = name
        establishedUntil = Date().addingTimeInterval(600)
        nudgeChecks.removeAll()
        nudgedThisDrift = false
        store?.set(name, forKey: "mainTask")
        store?.set(Date(), forKey: "mainTaskAt")
        Log.info("[named] \(was ?? "nothing") is really \(name)\(kept ? "" : " (for now)")")
        model?.focusUpdate(task: name, activity: nil, call: timeline.last?.call)
        return kept
    }

    /// Undone in Settings: look at it again with fresh eyes.
    func forgetName(_ d: NamedDoc) {
        DocNames.shared.remove(d)
        for i in timeline.indices where Self.dayKey(timeline[i].snapshot) == d.key && timeline[i].topic == d.name {
            timeline[i].topic = nil
            verdictCache[timeline[i].snapshot.contextKey] = nil
        }
    }

    /// You were away: forget the old task and judge what you're doing now from scratch.
    private func startFresh(awayFor seconds: TimeInterval) {
        // Away because you took a break: you're coming back to the same thing.
        let onBreak = snoozedUntil != nil || awayOnBreak
        awayOnBreak = false
        if onBreak, seconds < 1800 { sessionStart = Date(); return }
        Log.info("[away] back after \(Int(seconds / 60)) min — forgetting \(mainTask ?? "no task"), starting fresh")
        sessionStart = Date()
        mainTask = nil
        nudgeChecks.removeAll()
        establishedUntil = nil
        nudgedThisDrift = false
        lastOnTask = nil
        verdictCache.removeAll()
        nowNames.removeAll(); PageLinks.shared.forgetNow(); switched = nil; jumpedAt = nil; sides.removeAll()
        store?.removeObject(forKey: "mainTask")
        model?.focusUpdate(task: nil, activity: nil, call: nil)
    }

    // MARK: Loop

    private func tick() {
        let idle = ActivityMonitor.idleSeconds
        // No ticks for a while means the Mac was asleep.
        if awaySince == nil, Date().timeIntervalSince(lastTick) >= awayReset { awaySince = lastTick }
        lastTick = Date()
        if idle >= awayReset, awaySince == nil {
            awaySince = Date().addingTimeInterval(-idle)
        } else if idle < 60, let since = awaySince, timeline.last?.snapshot.bundleID != "com.apple.loginwindow" {
            // Back at the same window you left: no context change fires, so check here.
            awaySince = nil
            if Date().timeIntervalSince(since) >= awayReset {
                startFresh(awayFor: Date().timeIntervalSince(since))
                requestJudge()
            }
        }
        if awaySince == nil { awayOnBreak = false }
        if let until = snoozedUntil {
            // A break counts whether you stay at the Mac or not.
            if Date() < until { model?.breakTick(seconds: 15) } else { model?.endBreak() }
            if snoozedUntil != nil { return }
        }
        guard awaySince == nil else { return }   // no focus credit or nudges while you're away
        guard var last = timeline.popLast() else { return }
        last.end = Date()
        timeline.append(last)
        if updateTask() { model?.focusUpdate(task: mainTask, activity: nil, call: last.call) }
        model?.focusTick(onTask: last.call == .onTask, seconds: 15)
        if last.call == .onTask, let name = Self.dayName(topic: last.topic, task: mainTask, yours: yourName(for: last.snapshot) != nil, typed: switched?.name) {
            model?.day.add(name, key: Self.dayKey(last.snapshot), seconds: 15)
        }
        // Same window for minutes: look again, its content has probably changed.
        if let seen = verdictCache[last.snapshot.contextKey], Date().timeIntervalSince(seen.at) >= cacheTTL { requestJudge() }
        if last.call == .offTask, nudgesThisDrift < maxNudgesPerDrift, nudgedThisDrift, let lastNudgeAt,
           Date().timeIntervalSince(lastNudgeAt) > renudgeSeconds {
            apply(call: .offTask, task: nil, to: last.snapshot, source: "repeat")
        }
    }

    /// The name this stretch goes under in “Your day”: a page that belongs to the task counts for the task.
    nonisolated static func dayName(topic: String?, task: String?, yours: Bool, typed: String? = nil) -> String? {
        guard let topic else { return task }
        guard let task, !yours else { return topic }
        if task == typed { return isPart(topic, of: task) ? task : topic }
        return related(topic, task) ? task : topic
    }

    /// One model call at a time; a switch during a call queues one more check of the newest screen.
    private func requestJudge() {
        if judging { pendingJudge = true; return }
        judging = true
        judgeTask = Task {
            await judgeCurrent()
            if Task.isCancelled { return }
            judging = false
            if pendingJudge {
                pendingJudge = false
                requestJudge()
            }
        }
    }

    private func judgeCurrent() async {
        guard let snap = timeline.last?.snapshot else { return }
        guard snap.bundleID != Bundle.main.bundleIdentifier else { return }

        let host = snap.url.flatMap { URL(string: $0)?.host() }?.lowercased() ?? ""
        // Password apps are never read.
        if let b = snap.bundleID, Self.neutralApps.contains(b) || ControlRules.isVault(b) || snap.isPrivate || Self.neutralSites.contains(where: { host == $0 }) {
            apply(call: .neutral, task: nil, to: snap, source: "rule")
            return
        }
        if PageLinks.shared.allowed[snap.contextKey] != nil {
            apply(call: .onTask, task: nil, to: snap, source: "you said")
            return
        }
        if let cached = verdictCache[snap.contextKey], Date().timeIntervalSince(cached.at) < cacheTTL {
            apply(call: cached.call, task: cached.task, to: snap, source: "cache")
            return
        }
        guard Brain.isAvailable else { return }
        if let about = subject(snap) { await lookAtSession(snap, about); return }

        let started = Date()
        model?.setStatus("Reading \(snap.appName)…")
        defer { model?.setStatus(nil) }
        let screen = await ScreenReader.readWindow(of: snap.pid, maxChars: 1500, pageOnly: true)
        if Task.isCancelled { return }
        model?.screenProblem = ScreenReader.problem
        guard timeline.last?.snapshot.contextKey == snap.contextKey else { return }   // you moved on: this text may be another window's
        guard let screen else {
            // Can't see it, so don't guess. A named AI chat still says what it's about.
            let chat = Self.aiChatTopic(snap)
            apply(call: chat == nil ? .neutral : .onTask, task: chat, to: snap, source: "unread")
            return
        }
        model?.memory.observe("Screen of \(snap.oneLine):\n\(screen.prefix(500))")
        readChatScreen(snap, text: screen)

        // Texting is a break from work unless the chat is about the work; no AI needed to know that.
        if snap.bundleID == "com.apple.MobileSMS" {
            let about = mainTask.map { Self.isGrounded($0, in: screen) } ?? false
            record(.init(call: about ? .onTask : .offTask, task: nil, text: screen), snap, "chat", started)
            return
        }
        do {
            await ModelGate.shared.waitForCommands()
            if Task.isCancelled { return }
            await ModelGate.shared.beginForeground()
            model?.memory.yieldToFocus()
            model?.setStatus("Checking \(snap.appName)…")
            let v: ScreenVerdict
            do { v = try await Brain.judgeScreen(Self.prompt(for: snap, text: screen)) } catch {
                await ModelGate.shared.endForeground(); throw error
            }
            await ModelGate.shared.endForeground()
            if Task.isCancelled { return }
            Log.info("[saw] \(v.activity)")
            record(Self.settle(v, snap: snap, text: screen), snap, "screen", started)
        } catch {
            if Task.isCancelled { return }
            Log.error("Screen judge failed: \(error)")
            apply(call: .neutral, task: nil, to: snap, source: "failed")
        }
    }

    /// The title says what it's about; the conversation only says which side of the project it is.
    private func lookAtSession(_ snap: ActivitySnapshot, _ about: SessionName.Subject) async {
        let started = Date()
        model?.setStatus("Reading \(snap.appName)…")
        defer { model?.setStatus(nil) }
        let screen = await ScreenReader.readWindow(of: snap.pid, maxChars: 1500, pageOnly: true, chatOnly: snap.url == nil)
        if Task.isCancelled { return }
        model?.screenProblem = ScreenReader.problem
        guard timeline.last?.snapshot.contextKey == snap.contextKey else { return }
        if let screen {
            model?.memory.observe("Screen of \(snap.oneLine):\n\(screen.suffix(500))")
            if about.isProject {
                await ModelGate.shared.waitForCommands()
                if Task.isCancelled { return }
                await ModelGate.shared.beginForeground()
                model?.memory.yieldToFocus()
                let area = try? await Brain.workArea(session: about.name, text: screen)
                await ModelGate.shared.endForeground()
                if Task.isCancelled { return }
                Log.info("[side] \(about.name): \(area?.rawValue ?? "couldn't tell")")
                if let area { sides[snap.contextKey, default: .init()].saw(area); if area.label != nil { remember(about.name) } }
            }
        }
        record(.init(call: .onTask, task: sessionName(snap), text: screen ?? ""), snap, "session", started)
    }

    struct Reading {
        var call: FocusCall
        var task: String?
        var text: String
    }

    nonisolated static func prompt(for snap: ActivitySnapshot, text: String) -> String {
        var lines = ["App: \(snap.appName)"]
        if let t = ContextDetection.normalize(snap.windowTitle) { lines.append("Window title: \(t.prefix(100))") }
        if let u = snap.url { lines.append("Web address: \(u.split(separator: "?").first.map(String.init)?.prefix(100) ?? "")") }
        if let h = WorkName.hint(snap) { lines.append(h) }
        lines.append("Text on the screen:\n\"\"\"\n\(text)\n\"\"\"")
        return lines.joined(separator: "\n")
    }

    /// Checks the model's answer against the screen: a topic counts only if its words are really there.
    nonisolated static func settle(_ v: ScreenVerdict, snap: ActivitySnapshot, text: String) -> Reading {
        var call = v.call
        if call == .neutral, isDistraction(snap) { call = .offTask }
        if WorkName.isWriting(snap) { call = .onTask }
        if isSignIn(snap) { return Reading(call: .neutral, task: nil, text: text) }
        var task = cleanTask(v.topic)
        if let t = task, !isGrounded(t, in: snap.oneLine + "\n" + text) || isJustTheApp(t, snap) { task = nil }
        task = WorkName.pick(snap, text: text, topic: task)
        if let chat = aiChatTopic(snap) { call = .onTask; task = chat }
        if let t = task, SitePage.onlyRepeats(t, snap) { task = nil }
        return Reading(call: call, task: call == .onTask ? task : nil, text: text)
    }

    nonisolated static func isSignIn(_ snap: ActivitySnapshot) -> Bool {
        let u = (snap.url ?? "").lowercased().split(separator: "?").first.map(String.init) ?? ""
        return u.contains("accounts.google.com") || u.range(of: #"/(sign-?in|log-?in|oauth\d?|sso|auth)(/|$)"#, options: .regularExpression) != nil
    }

    /// The document or page name, when the model named no usable topic: better than keeping the old task.
    nonisolated static func titleTopic(_ snap: ActivitySnapshot) -> String? {
        guard var t = ContextDetection.normalize(snap.windowTitle), !t.contains("://") else { return nil }
        // Judged whole, before the cut: a slogan cut to six words looks like a name.
        if SitePage.isGeneric(title: t, url: snap.url, app: snap.appName) { return nil }
        if let r = t.range(of: " - Google Chrome") { t = String(t[..<r.lowerBound]) }
        for sep in [" | ", " — ", " – ", " - Google ", " - YouTube"] {
            if let r = t.range(of: sep) { t = String(t[..<r.lowerBound]) }
        }
        t = t.split(separator: " ").prefix(6).joined(separator: " ")
        guard let clean = cleanTask(t), clean.count >= 4, !isJustTheApp(clean, snap),
              !["start page", "new tab", "home", "untitled", "login", "sign in"].contains(clean.lowercased()) else { return nil }
        return clean
    }

    private func record(_ r: Reading, _ snap: ActivitySnapshot, _ source: String, _ started: Date) {
        Log.info(String(format: "[look] %@ task=%@ (%.1fs, read %d characters) %@", r.call.rawValue, r.task ?? "-",
                        Date().timeIntervalSince(started), r.text.count, snap.oneLine))
        let mine = yourName(for: snap)
        let r = mine.map { Reading(call: .onTask, task: $0, text: r.text) } ?? r
        verdictCache[snap.contextKey] = (r.call, r.task, Date())
        if timeline.last?.snapshot.contextKey == snap.contextKey {
            apply(call: r.call, task: r.task, to: snap, source: source)
        } else if let i = timeline.lastIndex(where: { $0.snapshot.contextKey == snap.contextKey }) {
            timeline[i].call = r.call   // you moved on already; still credit that screen
            timeline[i].topic = r.task
        }
    }

    private func readChatScreen(_ snap: ActivitySnapshot, text: String) {
        let isChatApp = snap.bundleID.map { ReminderEngine.chatApps.contains($0) } ?? false
        let isChatSite = ReminderEngine.chatSites.contains { (snap.url ?? "").contains($0) }
        if isChatApp || isChatSite { model?.reminders.considerScreen(app: snap.appName, bundleID: snap.bundleID, text: text) }
    }

    /// Generic words that don't say what the task is.
    nonisolated static let genericWords: Set<String> = [
        "study", "studying", "prep", "practice", "packet", "work", "working", "homework", "session", "review",
        "the", "and", "for", "with", "task", "project", "assignment", "notes", "reading", "writing", "test", "class",
        "your", "document", "slides", "spreadsheet", "untitled", "questions",
        "is", "are", "to", "of", "in", "on", "at", "by", "or", "an", "it", "as", "be", "my", "from", "how", "what", "where", "this", "that",
    ]

    /// True if a distinctive word of the task name appears in what's on screen.
    nonisolated static func isGrounded(_ task: String, in text: String) -> Bool {
        func tokens(_ s: String) -> Set<String> {
            Set(s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 2 })
        }
        // "Marketing" on a page doesn't make it part of "Tether - Marketing".
        let key = tokens(SessionName.split(task).project).subtracting(genericWords)
        return !key.isEmpty && !key.isDisjoint(with: tokens(text))
    }

    nonisolated static let aiApps: Set<String> = ["com.anthropic.claudefordesktop", "com.openai.chat", "com.openai.codex"]
    nonisolated static let aiSites = ["claude.ai", "chatgpt.com", "gemini.google.com"]

    /// "Garden planner app — Claude" → "Garden planner app". Nil for untitled or new chats.
    nonisolated static func aiChatTopic(_ snap: ActivitySnapshot) -> String? {
        let host = snap.url.flatMap { URL(string: $0)?.host() }?.lowercased() ?? ""
        let isAI = snap.bundleID.map { aiApps.contains($0) } ?? false
        guard isAI || aiSites.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }
        var t = snap.windowTitle ?? ""
        if SitePage.isGeneric(title: t, url: snap.url, app: snap.appName) || isSignIn(snap) { return nil }
        // On its way through a sign-in, the address is already the AI's while the title is still the other site's.
        if t.range(of: #"^\W*(sign|log)[ -]?(in|out|up)\b"#, options: [.regularExpression, .caseInsensitive]) != nil || (snap.url ?? "").split(separator: "?").first?.lowercased().contains("oauth") == true { return nil }
        for cut in [" - Google Chrome", " — Claude", " - Claude", "ChatGPT - ", " | ChatGPT", " - Gemini"] {
            t = t.replacingOccurrences(of: cut, with: "")
        }
        if let dash = t.range(of: " - Google Chrome") { t = String(t[..<dash.lowerBound]) }
        t = t.trimmingCharacters(in: .whitespaces)
        let generic: Set<String> = ["claude", "chatgpt", "gemini", "new chat", "new session", "explore", "open", "home", "code", "cowork", "chat", "chats", "projects", "artifacts",
                                    "settings", "customize", "search", "recents", "library", "untitled", "scheduled", "save", ""]
        guard !generic.contains(t.lowercased()), t.count >= 3 else { return nil }
        return t.count <= 60 ? t : t.split(separator: " ").prefix(6).joined(separator: " ")
    }

    /// "Claude" or "Safari" names the app, not what you're doing in it.
    nonisolated static func isJustTheApp(_ task: String, _ snap: ActivitySnapshot) -> Bool {
        func tokens(_ s: String) -> Set<String> {
            Set(s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 2 })
        }
        let host = snap.url.flatMap { URL(string: $0)?.host() } ?? ""
        let key = tokens(task).subtracting(genericWords)
        return key.isSubset(of: tokens(snap.appName + " " + host + " app"))
    }

    /// The fast model sometimes puts a label or the window title where the task name goes.
    nonisolated static func cleanTask(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”.")))
        let bad = ["ontask", "offtask", "neutral", "none", "none yet", "unknown", ""]
        guard !bad.contains(t.lowercased()), !t.contains("—"), !t.contains("“"),
              (1...6).contains(t.split(separator: " ").count) else { return nil }
        return t
    }

    // MARK: Decisions

    private func apply(call: FocusCall, task: String?, to snap: ActivitySnapshot, source: String) {
        // The name you gave it comes before the AI's, and naming it made it work.
        let mine = yourName(for: snap) ?? linked(snap)
        let call = mine == nil ? call : .onTask, task = mine ?? task
        if var last = timeline.popLast() {
            last.call = call
            if call == .onTask, let task { last.topic = task }
            timeline.append(last)
        }
        if call == .onTask, let task { jump(to: task, from: snap) }
        updateTask()
        if call == .onTask, mainTask != nil {
            store?.set(mainTask, forKey: "mainTask")
            store?.set(Date(), forKey: "mainTaskAt")
        }
        model?.focusUpdate(task: mainTask, activity: nil, call: call)

        switch call {
        case .onTask:
            lastOnTask = snap
            nudgesThisDrift = 0
            if nudgedThisDrift {
                nudgedThisDrift = false
                GlowOverlay.flash(aroundWindowOf: snap.pid)
                model?.showPraise(task: mainTask)
            }
        case .offTask:
            guard hasEstablishedTask else {
                Log.info("[hold] off task, but only \(Int(onTaskSeconds(inLast: 1200)))s on task so far")
                return
            }
            if onBreak { Log.info("[hold] on a break"); return }
            if let lastNudgeAt, Date().timeIntervalSince(lastNudgeAt) < renudgeSeconds { return }
            if nudgesThisDrift >= maxNudgesPerDrift { return }
            confirmThenNudge(snap, source: source)
        case .neutral:
            break
        }
    }

    /// Your task is the work you've spent the most time on in the last 5 minutes. Hopping between tabs of
    /// one job doesn't change it; about 45 seconds on something new does. Returns true if it changed.
    @discardableResult
    func updateTask() -> Bool {
        let now = Date()
        let slices = timeline.indices.compactMap { i -> TopicSlice? in
            let e = timeline[i]
            guard e.call == .onTask, let topic = e.topic else { return nil }
            return TopicSlice(topic: topic, start: max(e.start, switched?.at ?? e.start, jumpedAt ?? e.start), end: i == timeline.count - 1 ? now : e.end)
        }
        let picked = Self.pickTask(current: mainTask, slices: slices, now: now, yours: Set(DocNames.shared.list.map { $0.name.lowercased() } + nowNames.values.map { $0.lowercased() } ), typed: switched?.name)
        guard let picked, picked != mainTask else { return false }
        Log.info("[task] now working on: \(picked)\(mainTask.map { " (was \($0))" } ?? "")")
        mainTask = picked
        return true
    }

    nonisolated struct TopicSlice {
        let topic: String
        let start: Date
        let end: Date
    }

    nonisolated static func related(_ a: String, _ b: String) -> Bool {
        // Two sides of one project are two things to be working on.
        if let x = SessionName.split(a).area, let y = SessionName.split(b).area, x != y { return false }
        return a.lowercased() == b.lowercased() || isGrounded(a, in: b) || isGrounded(b, in: a)
    }

    /// "Biology worksheet" is part of the "Biology" you typed. "English essay" isn't part of your "History essay".
    nonisolated static func isPart(_ topic: String, of typed: String) -> Bool {
        topic.lowercased() == typed.lowercased() || WorkName.all(of: typed, in: topic)
    }

    /// Groups the last `window` seconds of work by topic (topics sharing a distinctive word are one job)
    /// and keeps the current task unless another job has had more time and at least `minSwitch` seconds.
    nonisolated static func pickTask(current: String?, slices: [TopicSlice], now: Date,
                         window: TimeInterval = 300, minSwitch: TimeInterval = 45, yours: Set<String> = [], typed: String? = nil) -> String? {
        // Names you gave are exact: your English essay isn't your History essay because both say “essay”.
        func related(_ a: String, _ b: String) -> Bool {
            if let typed, a == typed || b == typed, !yours.contains((a == typed ? b : a).lowercased()) { return isPart(a == typed ? b : a, of: typed) }
            return yours.contains(a.lowercased()) || yours.contains(b.lowercased()) ? a.lowercased() == b.lowercased() : Self.related(a, b)
        }
        let cutoff = now.addingTimeInterval(-window)
        var groups: [(name: String, seconds: TimeInterval, latest: Date)] = []
        for s in slices {
            let secs = s.end.timeIntervalSince(max(s.start, cutoff))
            guard secs > 0 else { continue }
            if let g = groups.firstIndex(where: { related($0.name, s.topic) }) {
                groups[g].seconds += secs
                if s.end >= groups[g].latest { groups[g].latest = s.end; groups[g].name = s.topic }
            } else {
                groups.append((s.topic, secs, s.end))
            }
        }
        guard let best = groups.max(by: { $0.seconds < $1.seconds }) else { return current }
        guard let current else { return best.name }
        if related(best.name, current) { return current }
        let currentSeconds = groups.filter { related($0.name, current) }.reduce(0) { $0 + $1.seconds }
        return best.seconds >= minSwitch && best.seconds > currentSeconds ? best.name : current
    }

    // MARK: Double-check before nudging

    /// Nudges only after a second look at the screen agrees it's a distraction and not more of the same work.
    private func confirmThenNudge(_ snap: ActivitySnapshot, source: String) {
        if let task = mainTask, Self.isGrounded(task, in: snap.oneLine) {
            Log.info("[verify] no nudge: \(snap.appName) mentions \(task)")
            markWork(snap, partOfTask: true)
            return
        }
        if let c = nudgeChecks[snap.contextKey], Date().timeIntervalSince(c.at) < cacheTTL {
            if c.distraction { nudge(snap, source: source) } else { markWork(snap, partOfTask: true) }
            return
        }
        guard !checkingNudge else { return }
        checkingNudge = true
        confirmRun += 1
        let run = confirmRun
        confirmTask = Task {
            defer { if run == confirmRun { checkingNudge = false } }   // another check may have taken over
            let there = Date().timeIntervalSince(Self.driftStart(timeline.map { ($0.call, $0.start) }) ?? Date())
            if there < settleSeconds { try? await Task.sleep(for: .seconds(settleSeconds - there)) }
            if Task.isCancelled { return }
            guard let last = timeline.last, last.snapshot.contextKey == snap.contextKey else {
                // From one distraction to the next is still the same drift: check the one that's up now.
                if let last = timeline.last, last.call == .offTask { checkingNudge = false; apply(call: .offTask, task: nil, to: last.snapshot, source: source) }
                return
            }
            model?.setStatus("Double-checking \(snap.appName)…")
            guard let screen = await ScreenReader.readWindow(of: snap.pid, maxChars: 900, pageOnly: true) else {
                if Task.isCancelled { return }
                model?.screenProblem = ScreenReader.problem
                model?.setStatus(nil)
                Log.info("[verify] no nudge: couldn't read \(snap.appName)")
                return
            }
            if Task.isCancelled { return }
            if let task = mainTask, Self.isGrounded(task, in: screen) {
                model?.setStatus(nil)
                Log.info("[verify] no nudge: the screen mentions \(task)")
                markWork(snap, partOfTask: true)
                return
            }
            if snap.bundleID == "com.apple.MobileSMS" { model?.setStatus(nil); nudge(snap, source: source); return }
            let recentWork = Array(Set(timeline.suffix(40).filter { $0.call == .onTask }.map(\.snapshot.oneLine))).prefix(6)
            var lines = ["The user's task: \(mainTask ?? "unknown")"]
            if !recentWork.isEmpty { lines.append("Screens they used for it in the last few minutes:\n- " + recentWork.joined(separator: "\n- ")) }
            lines.append("Screen now: \(snap.oneLine)")
            lines.append("Text on that screen:\n\"\"\"\n\(screen)\n\"\"\"")
            await ModelGate.shared.waitForCommands()
            if Task.isCancelled { return }
            await ModelGate.shared.beginForeground()
            model?.memory.yieldToFocus()
            let check = try? await Brain.checkNudge(lines.joined(separator: "\n"))
            await ModelGate.shared.endForeground()
            if Task.isCancelled { return }
            model?.setStatus(nil)
            guard let check else { Log.error("Nudge check failed; staying quiet"); return }
            let distraction = check.distraction && !check.partOfTask
            nudgeChecks[snap.contextKey] = (distraction, Date())
            Log.info("[verify] \(distraction ? "nudge" : "no nudge") (part of task: \(check.partOfTask), distraction: \(check.distraction)) \(check.why) — \(snap.oneLine)")
            guard let last = timeline.last, last.snapshot.contextKey == snap.contextKey else {   // you already moved on
                if let last = timeline.last, last.call == .offTask { checkingNudge = false; apply(call: .offTask, task: nil, to: last.snapshot, source: source) }
                return
            }
            if distraction { nudge(snap, source: source) } else { markWork(snap, partOfTask: check.partOfTask) }
        }
    }

    /// Since when you've been off your work: hopping between videos doesn't start the count again.
    nonisolated static func driftStart(_ all: [(call: FocusCall?, start: Date)]) -> Date? {
        guard all.last?.call == .offTask else { return all.last?.start }
        let work = all.lastIndex { $0.call == .onTask }.map { $0 + 1 } ?? 0
        return all[work...].first { $0.call == .offTask }?.start
    }

    private func markWork(_ snap: ActivitySnapshot, partOfTask: Bool) {
        let call: FocusCall = partOfTask ? .onTask : .neutral
        verdictCache[snap.contextKey] = (call, nil, Date())
        if var last = timeline.popLast() {
            if last.snapshot.contextKey == snap.contextKey { last.call = call }
            timeline.append(last)
        }
        nudgedThisDrift = false
        if partOfTask { nudgesThisDrift = 0 }
        model?.focusUpdate(task: mainTask, activity: nil, call: call)
    }

    private func nudge(_ snap: ActivitySnapshot, source: String) {
        guard !onBreak, tickTimer != nil || AppModel.isTest, model?.quiet != true, mainTask != nil, yourName(for: snap) == nil, linked(snap) == nil else { return }   // you may have answered, or gone, while it checked
        if let lastNudgeAt, Date().timeIntervalSince(lastNudgeAt) < renudgeSeconds { return }
        lastNudgeAt = Date()
        nudgedThisDrift = true
        nudgesThisDrift += 1
        let message = nudgeText(app: snap.appName)
        Log.info("[nudge] (\(source)) \(message)")
        model?.showNudge(message: message, offApp: snap.appName, backTo: workBefore(snap), about: snap)
    }

    /// Where “Back to it” goes from this screen.
    func workBefore(_ off: ActivitySnapshot?) -> ActivitySnapshot? {
        GoBack.target(last: lastOnTask, before: timeline.map { ($0.snapshot, $0.call) }, from: off)
    }

    private func nudgeText(app: String) -> String {
        let task = mainTask ?? "your work"
        let options = [
            "\(app) can wait — back to \(task)?",
            "You were in the middle of \(task). Back to it?",
            "Quick check: \(task) is still open.",
            "Let's finish \(task) first, then \(app).",
        ]
        nudgeIndex += 1
        return options[nudgeIndex % options.count]
    }

    var hasEstablishedTask: Bool {
        guard mainTask != nil else { return false }
        if let establishedUntil, Date() < establishedUntil { return true }
        return onTaskSeconds(inLast: 20 * 60) >= establishedSeconds
    }

    func onTaskSeconds(inLast window: TimeInterval) -> TimeInterval {
        let cutoff = Date().addingTimeInterval(-window)
        return timeline.filter { $0.call == .onTask }.reduce(0) { sum, e in
            let end = e.snapshot.contextKey == timeline.last?.snapshot.contextKey && e.start == timeline.last?.start ? Date() : e.end
            return sum + max(0, end.timeIntervalSince(max(e.start, cutoff)))
        }
    }
}
