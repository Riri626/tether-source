import ScreenCaptureKit
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import SwiftUI

/// Does things on your Mac: what you tell it to, what a reminder needs, and (if you let it) taking you back to work.
/// Every step shows in the bar with a Stop button, pressing Esc twice stops it too, moving the mouse takes over, and anything that sends, spends, deletes
/// or closes asks you first, unless you've turned on “Bypass permissions”.
@MainActor
final class ControlEngine: ObservableObject {
    enum Level: String, CaseIterable {
        case off, ask, auto
        var title: String {
            switch self {
            case .off: "Off"
            case .ask: "Only when I say so"
            case .auto: "On its own too"
            }
        }
    }

    weak var model: AppModel?
    @Published var level = Level(rawValue: UserDefaults.standard.string(forKey: "controlLevel") ?? "") ?? .ask {
        didSet { UserDefaults.standard.set(level.rawValue, forKey: "controlLevel"); if level == .off { stop() } }
    }
    /// Nothing asks first. Off until you turn it on. What Tether refuses (password boxes, macOS's own questions) stays refused.
    @Published var bypass = UserDefaults.standard.bool(forKey: "bypassPermissions") {
        didSet {
            guard bypass != oldValue else { return }
            UserDefaults.standard.set(bypass, forKey: "bypassPermissions")
            Log.info("[control] bypass permissions \(bypass ? "on" : "off")")
            stop(); forget()   // Claude is told how it works at the start of a conversation
        }
    }
    @Published private(set) var busy = false

    private var work: Task<Void, Never>?
    private var escape: Any?
    private var hotKey: HotKey?
    private var goingBack: Task<Void, Never>?

    func start() {
        if quits == nil {
            quits = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { Background.quit() } }
        }
        if hotKey == nil { hotKey = HotKey { [weak self] in self?.talk() } }
        voice.onCommand = { [weak self] in self?.heard($0, more: $1) }
        voice.ready = { [weak self] text in self.flatMap { ControlPlanner.ready(text, at: $0.place) } }
        voice.onEnd = { [weak self] in if self?.keepBar != true, !AnswerCard.shared.isShown, !TopBar.shared.inUse { TopBar.shared.hide(); self?.watch() } }
        AnswerCard.shared.onHide = { [weak self] in if self?.voice.isOn != true, self?.busy != true, !TopBar.shared.inUse { TopBar.shared.hide(); self?.watch() } }
        voice.isWhole = { [weak self] text in
            guard let self else { return false }
            return ControlPlanner.isWhole(text, at: place) || question != nil && Spoken.meaning(of: text, busy: busy, asking: true) == .no
        }
        if switches == nil {
            switches = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
                guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                MainActor.assumeIsolated { self?.switched(to: app) }
            }
        }
    }

    // MARK: Where you are and what was just done

    private var switches: NSObjectProtocol?, quits: NSObjectProtocol?
    private var inFront: Place.App?
    private var before: Place.App?
    private(set) var place = Place()
    private var lastDone = Date.distantPast
    /// The last thing done, if the Mac may still be busy with it.
    private(set) var unsettled: ControlAction?
    /// A conversation goes stale: after this long, "it" no longer means the last thing.
    static let forgetAfter: TimeInterval = 600

    private func switched(to app: NSRunningApplication) {
        guard app.activationPolicy == .regular, let name = app.localizedName, app.processIdentifier != inFront?.pid, app.processIdentifier != getpid() else { return }
        before = inFront
        inFront = .init(name: name, pid: app.processIdentifier)
    }

    /// Looks again at what's in front, keeping what was just done.
    func lookAround() async {
        let front = NSWorkspace.shared.frontmostApplication
        var p = Date().timeIntervalSince(lastDone) < Self.forgetAfter ? place : Place()
        p.app = front?.localizedName
        p.previous = before
        p.running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            .compactMap { a in a.localizedName.map { .init(name: $0, pid: a.processIdentifier) } }
        p.browserInFront = Browser.isKnown(front?.bundleIdentifier)
        p.preferred = Browser.preferred
        if p.browserInFront { p.browser = front?.bundleIdentifier } else if let b = p.preferred { p.browser = b }
        p.url = nil
        if let b = p.browser { p.url = await Browser.currentURL(b) }
        place = p
    }

    // MARK: Talking

    let voice = VoiceSession()
    private var question: Answer?
    private var later: [String] = []
    /// The start of something you haven't finished saying, like "search YouTube for".
    private var half: (text: String, at: Date)?

    /// ⌃⌥T: opens the bar and listens, or closes it.
    func talk() {
        if voice.state != .off || TopBar.shared.isShown { return endConversation() }
        openBar()
    }

    /// `typing`: with the keyboard in it and the microphone off. With control off the bar only shows your day.
    func openBar(typing: Bool = false) {
        guard let model else { return }
        stayHere()   // you're about to ask for something
        if typing, voice.state != .off { keepBar = true; voice.end(); keepBar = false }
        if level != .off {
            warm()
            Task { await PlanModel.shared.prewarm(); await lookAround() }
            voice.vocabulary = Installed.names()
            if !typing { voice.start() }
        }
        model.notifier.refresh()
        if !TopBar.shared.isShown { TopBar.shared.show(model) }
        if typing { TopBar.shared.type() }
        watch()
    }

    /// Typed in Tether's own window: done in the app you were in before, with the bar showing how it goes.
    func ask(_ text: String) {
        guard level != .off, let model else { return }
        warm()
        if !TopBar.shared.isShown { TopBar.shared.show(model, small: true, passing: true) }
        watch()
        Task {
            if NSApp.isActive, let p = inFront?.pid, let app = NSRunningApplication(processIdentifier: p) {
                app.activate()
                for _ in 0..<20 where NSApp.isActive { try? await Task.sleep(for: .milliseconds(25)) }
            }
            heard(text, more: false)
        }
    }

    func endConversation() {
        later = []; half = nil
        voice.end()
        AnswerCard.shared.hide()
        TopBar.shared.hide()
        watch()
    }

    /// The microphone on or off; the bar stays, so you can go on typing.
    func toggleMicrophone() {
        if voice.isOn { keepBar = true; voice.end(); keepBar = false } else { voice.start() }
    }
    private var keepBar = false

    /// Typed in the same bar: treated just like something you said.
    func typed(_ text: String) {
        TopBar.shared.letGo()
        voice.keepAlive()
        if !text.isEmpty { heard(text, more: false) }
    }


    /// One sentence you said. You can add to it, change it or stop it while Tether is still busy.
    private func heard(_ text: String, more: Bool) {
        if more, busy {
            // "…, no, open Safari" and "…, stop" still change what's happening.
            if case .command(let t)? = Spoken.meaning(of: text, busy: true, asking: false) {
                later.append(ControlPlanner.bare(t))
                return
            }
        }
        guard let meaning = Spoken.meaning(of: text, busy: busy, asking: question != nil) else {
            // Not an answer, but a clear new request: that's what you want instead.
            if question != nil, ControlPlanner.isWhole(text, at: place) { later = []; stop(); run(command: text) }
            return
        }
        Log.info("[voice] heard a sentence (\(text.count) letters)")
        switch meaning {
        case .goodbye: endConversation()
        case .stop:
            later = []; half = nil
            stayHere()
            if busy { stop(byUser: true) } else { endConversation() }
        case .yes: answer(true)
        case .no: answer(false)
        case .instead(let t):
            later = []
            stop()
            run(command: t)
        case .command(let t):
            if busy { later.append(t) } else { run(command: t) }
        }
    }

    private func answer(_ yes: Bool) {
        question?.give(yes)
        BubbleController.shared.dismiss(kind: .control)
    }

    // MARK: Running

    func run(command: String) {
        // Typed or said, "no, open Safari" means the same.
        var c = switch Spoken.meaning(of: command, busy: false, asking: false) {
        case .command(let t)?, .instead(let t)?: t.trimmingCharacters(in: .whitespacesAndNewlines)
        default: ""
        }
        guard !c.isEmpty, level != .off else { return }
        let start = half
        half = nil
        if let start, Date().timeIntervalSince(start.at) < 30, !ControlPlanner.startsAnew(c, at: place) {
            c = start.text + " " + c
        } else if ControlPlanner.isUnfinished(c) {
            half = (ControlPlanner.bare(c), Date())
            Log.info("[control] waiting for the rest of the sentence")
            return begin { [weak self] in self?.finish("“\(ControlPlanner.bare(command))…” What comes next?") }
        }
        begin { [weak self, c] in
            guard let self else { return }
            let start = Date()
            await settle()
            await lookAround()
            var how = "at once"
            do {
                var steps = ControlPlanner.simple(c, at: place)
                if canThink, ControlPlanner.needsThought(c, steps) { return await think(c) }
                if steps == nil {
                    how = "with the AI"
                    say("Working out the steps…", for: c)
                    steps = try await ControlPlanner.plan(c, at: place)
                }
                guard !Task.isCancelled else { return }
                Log.info(String(format: "[control] understood %@ in %.2fs", how, Date().timeIntervalSince(start)))
                await perform(steps ?? [])
            } catch let f as ControlPlanner.Failure {
                let could = !canThink && model?.assistant.isOn != true
                if could, model?.quiet != true, let tip = model?.tips.take(.connect) {
                    BubbleController.shared.show(Bubble(kind: .info, title: "Tether", message: f.words + "\n" + tip, actions: [
                        BubbleAction(label: "Show me", primary: true) { [weak self] in self?.model?.tab = .settings; self?.endConversation(); AppDelegate.openHome?() }, model!.tips.off], seconds: 12))
                } else { finish(f.words + (could ? " Connect Claude in Tether's Settings for questions and longer jobs." : "")) }
            } catch is CancellationError {} catch {
                Log.error("Control plan failed: \(error)")
                finish("I didn't get that. Try it in fewer words.")
            }
        }
    }

    func run(_ steps: [ControlAction], why: String) {
        guard level != .off else { return }
        Log.info("[control] \(why): \(steps.map(\.words).joined(separator: ", "))")
        begin { [weak self] in await self?.lookAround(); await self?.perform(steps) }
    }

    /// Waits until the last step has really happened, and no longer.
    func settle() async {
        guard let a = unsettled else { return }
        unsettled = nil
        // Long done: waiting for it now would only wait for where you've gone since.
        guard Date().timeIntervalSince(lastDone) < 4 else { return }
        let start = Date()
        func passed(_ s: Double) -> Bool { Date().timeIntervalSince(start) >= s || Task.isCancelled }
        func front() -> NSRunningApplication? { NSWorkspace.shared.frontmostApplication }
        switch a {
        case .openFile:
            // Whatever opens it takes a moment to come to the front.
            let was = front()?.processIdentifier
            while !passed(1.5), front()?.processIdentifier == was { try? await Task.sleep(for: .milliseconds(50)) }
            try? await Task.sleep(for: .milliseconds(300))
        case .openApp(let name), .bringBack(_, let name):
            while !passed(4) {
                if let f = front(), f.localizedName == name || Installed.app(named: name)?.url.lastPathComponent == f.bundleURL?.lastPathComponent, ActivityMonitor.hasWindow(f.processIdentifier) { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
        case .openURL, .goTo, .showTab:
            while !passed(3), !Browser.isBrowser(front()?.bundleIdentifier) { try? await Task.sleep(for: .milliseconds(40)) }
            try? await Task.sleep(for: .milliseconds(150))
        case .click, .press, .openResult, .search: try? await Task.sleep(for: .milliseconds(350))
        case .closeTab, .closeWindow, .quitApp, .fullScreen, .minimize: try? await Task.sleep(for: .milliseconds(400))
        default: try? await Task.sleep(for: .milliseconds(80))
        }
    }

    /// Pointer moves, scrolls and clicks from the ring: you're steering, so no bar and no waiting.
    func direct(_ a: ControlAction) {
        guard level != .off, AXIsProcessTrusted() else { return }
        _ = Hands.quick(a)
    }

    private func begin(_ body: @escaping () async -> Void) {
        stop()
        busy = true
        yours = .distantPast; moved = 0
        watch()
        work = Task { [weak self] in
            await body()
            guard !Task.isCancelled, let self else { return }
            ended()
            voice.keepAlive()
            if !later.isEmpty { run(command: later.removeFirst()) }
        }
    }

    func stop(byUser: Bool = false) {
        if goingBack != nil { stayHere(clock); BubbleController.shared.dismiss(kind: .nudge) }
        if byUser { later = []; half = nil }
        guard busy else { return }
        work?.cancel()
        ended()
        if byUser { finish("Stopped.") }
    }

    private func ended() {
        work = nil
        busy = false
        watch()
        TopBar.shared.leaveSoon { [weak self] in self?.busy == true || self?.voice.isOn == true || AnswerCard.shared.isShown }
    }

    // MARK: You're always in control

    /// When you last moved the mouse or typed yourself while Tether was working.
    private var yours = Date.distantPast
    private var moved: CGFloat = 0, movedAt = Date.distantPast
    private var lastEscape = Date.distantPast
    static let resumeAfter: TimeInterval = 1

    /// Watches the mouse and keyboard only while Tether is working or its bar is open.
    private func watch() {
        let needed = busy || TopBar.shared.isShown
        if needed, escape == nil {
            escape = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .mouseMoved, .leftMouseDown, .scrollWheel]) { [weak self] e in
                // What Tether does itself is marked, so it never mistakes its own hands for yours.
                guard e.cgEvent?.getIntegerValueField(.eventSourceUserData) != Hands.mark else { return }
                let kind = e.type, code = kind == .keyDown ? e.keyCode : 0, far = kind == .mouseMoved ? hypot(e.deltaX, e.deltaY) : 0
                MainActor.assumeIsolated { self?.you(kind, code, far) }
            }
        } else if !needed, let e = escape { NSEvent.removeMonitor(e); escape = nil }
    }

    private func you(_ kind: NSEvent.EventType, _ code: UInt16, _ far: CGFloat) {
        let now = Date()
        if kind == .keyDown, code == 53 {
            defer { lastEscape = now }
            if now.timeIntervalSince(lastEscape) < 1 {
                lastEscape = .distantPast
                stayHere()
                if busy { stop(byUser: true) }
                return endConversation()
            }
            return
        }
        guard busy, question == nil else { return }
        if kind == .mouseMoved {
            // A nudged desk isn't you taking over.
            if now.timeIntervalSince(movedAt) > 0.4 { moved = 0 }
            moved += far; movedAt = now
            guard moved > 40 else { return }
        }
        yours = now
    }

    /// If you've taken the mouse or keyboard, waits until you've paused.
    private func waitForYou() async {
        guard Date().timeIntervalSince(yours) < Self.resumeAfter else { return }
        say("You've got it. I'll go on when you pause.")
        while !Task.isCancelled, Date().timeIntervalSince(yours) < Self.resumeAfter { try? await Task.sleep(for: .milliseconds(100)) }
    }

    private func perform(_ steps: [ControlAction]) async {
        AnswerCard.shared.hide()   // that answer was to something else
        var printed: (command: String, result: Shell.Result)?
        for (i, a) in steps.enumerated() {
            if i == 0 { await settle(); place.last = [] }
            let did: Did
            if case .command(let c) = a {
                did = await step(a) {
                    let r = await Background.run(c, wait: 20)
                    if case .problem(let p) = r.end { return .problem(p) }
                    printed = (c, r)
                    return .done
                }
            } else { did = await step(a) }
            switch did {
            case .done: break
            case .stopped: return
            case .declined: return finish("Okay, I won't.")
            case .problem(let p): return finish(p)
            }
        }
        if Task.isCancelled { return }
        if let printed { return show(printed.command, printed.result) }
        finish("Done.", good: true)
        if voice.isOn { Task { [weak self] in try? await Task.sleep(for: .seconds(2.2)); if let self, !busy, voice.isOn { model?.tips.show(.followUp) } } }
    }

    /// What a command printed, in the card.
    private func show(_ command: String, _ r: Shell.Result) {
        BubbleController.shared.dismiss(kind: .control)
        let card = AnswerCard.shared, text = r.text.replacingOccurrences(of: "```", with: "’’’")
        remember(r.text)
        card.begin(command)
        card.finish((text.isEmpty ? "It finished and printed nothing." : "```\n\(text)\n```") + (r.end == .running ? "\n\nStill running." : "")
            + (command.range(of: #"\bsudo\b"#, options: .regularExpression) != nil ? "\n\nCommands with sudo need your password. Say “open Terminal and run” and the command, then type it there." : ""), brief: text.isEmpty)
    }

    enum Did { case done, stopped, declined, problem(String) }

    /// How a question looks when “Is this okay?” isn't enough.
    struct Question {
        var title = "Is this okay?"
        var message: String?
        /// The whole command or address, exactly as it will be used.
        var detail: String?
        var warning: String?
        var yes = "Yes, do it"
        var seconds: Double = 30
        /// Circled on the screen while it asks.
        var circle: CGRect?
    }

    /// One step: waits for the last one, checks the rules, asks you if needed, and does it. The only way anything
    /// Tether does for you gets done, whether you said it or Claude is working it out. `ask`: ask in any case.
    func step(_ a: ControlAction, ask: Question? = nil, in pid: pid_t? = nil, by hands: (() async -> Hands.Outcome)? = nil) async -> Did {
        // Opening an app needs no hands, and going back does what it can without them.
        let onlyOpens = switch a { case .openApp, .bringBack: true; default: false }
        guard onlyOpens || AXIsProcessTrusted() else { return .problem("Turn on Accessibility for Tether in System Settings first.") }
        await settle()
        if Task.isCancelled { return .stopped }
        await waitForYou()
        if Task.isCancelled { return .stopped }
        let front = NSWorkspace.shared.frontmostApplication
        if let pid, front?.processIdentifier != pid { return .problem("Another app is in front now. Look again first.") }
        let secure = if case .type = a { await Hands.inPasswordBox(front?.processIdentifier) } else { false }
        var question = ask
        switch ControlRules.verdict(a, front: front?.bundleIdentifier, secureField: secure) {
        case .refuse(let why): return .problem(why + ".")
        case .ask: question = question ?? Self.question(for: a)
        case .fine: break
        }
        if skips(a) { question = nil }
        func moved() -> Bool { a.isInFront && NSWorkspace.shared.frontmostApplication?.processIdentifier != front?.processIdentifier }
        if let question {
            guard await approve(a, in: a.isInFront ? front?.localizedName : nil, question) else { return Task.isCancelled ? .stopped : .declined }
            // The answer was about the app that was in front when it was asked.
            if Task.isCancelled { return .stopped }
            if moved() { return .problem("You switched apps, so I stopped.") }
        }
        if question == nil || thinking { say(a.words + "…") }
        let outcome = if let hands { await hands() } else { await Hands.perform(a, front: front?.processIdentifier, browser: place.browser, model: model) }
        switch outcome {
        case .done: break
        case .problem(let p): return .problem(p)
        case .check(let label):
            // Not quite the name you said, or a button that does something serious: show you which one it is.
            guard await approve(.click(label), in: front?.localizedName, Question()) else { return Task.isCancelled ? .stopped : .declined }
            if Task.isCancelled { return .stopped }
            if moved() { return .problem("You switched apps, so I stopped.") }
            if case .problem(let p) = await Hands.press(label, in: front?.processIdentifier, sure: true) { return .problem(p) }
        }
        model?.event("Did: \(a.words)")
        let soFar = place.last
        place.apply(a)
        place.last = soFar + [a]
        lastDone = Date()
        unsettled = a
        if thinking { acted = true } else { meanwhile.append(a.words) }
        return .done
    }

    static func question(for a: ControlAction) -> Question {
        switch a {
        case .command(let c): question(about: c)
        case .terminal(let c): question(about: c, shown: true)
        case .type(let t): Question(title: "Type this?", detail: t, warning: Shell.warning(t))
        case .openFile(let u): Question(title: "Open this file?", message: "It isn't an ordinary document, so it could run something.", detail: u.path)
        default: Question()
        }
    }

    /// Whether this goes ahead without asking.
    private func skips(_ a: ControlAction) -> Bool { bypass && !Self.asksAnyway(a) }

    static func asksAnyway(_ a: ControlAction) -> Bool {
        switch a { case .command(let c), .terminal(let c), .type(let c): Shell.isDisaster(c); default: false }
    }

    func approve(_ a: ControlAction, in app: String?, _ q: Question) async -> Bool {
        if skips(a) { return !Task.isCancelled }
        let answer = Answer()
        question = answer; asking = q
        defer { question = nil; asking = nil; if q.circle != nil { CircleMark.hide() } }
        if let c = q.circle { CircleMark.show(c, seconds: q.seconds) }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                answer.waiting = c
                if Task.isCancelled { return answer.give(false) }
                BubbleController.shared.show(Bubble(kind: .control, title: q.title, message: q.message ?? (q.detail == nil ? a.words + (app.map { " in \($0)" } ?? "") + "?" : app.map { "In \($0):" } ?? ""), actions: [
                    BubbleAction(label: q.yes, primary: true) { answer.give(true) },
                    BubbleAction(label: "No") { answer.give(false) },
                ], seconds: q.seconds, onClose: { answer.give(false) }, detail: q.detail, warning: q.warning, isQuestion: true))   // no answer means no
            }
        } onCancel: { Task { @MainActor in answer.give(false); BubbleController.shared.dismiss(kind: .control) } }
    }

    // MARK: Answers and longer jobs, with your Claude account

    private var talkNow: AssistantTalk?
    private var tidyUp: Task<Void, Never>?
    /// Claude is working on what you asked.
    private(set) var thinking = false
    private var acted = false
    /// Done without Claude since it last answered, so it can follow along.
    private var meanwhile: [String] = []

    /// What the assistant was shown last, for its next step.
    var seen: [Int: Outline.Item] = [:]
    var seenPage: Outline.Page?
    var seenIn: pid_t?
    var pictured: (frame: CGRect, scale: CGFloat)?
    /// Your own words, and everything it has been shown: addresses in there may be opened without asking.
    private(set) var known = ""
    private(set) var asked = ""
    /// The question on the screen now.
    private var asking: Question?
    /// Files it found for you, and the ones you let it read.
    var shown: Set<String> = [], agreed: Set<String> = []

    var canThink: Bool { model?.assistant.isReady == true }

    /// Starts Claude Code before you've finished your sentence, so the answer comes sooner.
    func warm() {
        guard canThink, let path = model?.assistant.path else { return }
        if let t = talkNow, !t.isOver, Date().timeIntervalSince(t.lastUsed) < Self.forgetAfter { return }
        forget()
        do {
            let t = try AssistantTalk(path: path, prompt: AssistantTools.prompt(bypass: bypass))
            t.onText = { AnswerCard.shared.write($0) }
            t.onStep = { AnswerCard.shared.doing($0) }
            t.onSeen = { [weak self] in self?.remember($0) }
            t.onTool = { [weak self] in await self?.tool($0, $1) ?? ToolAnswer("Tether is closing.", failed: true) }
            t.onFetch = { [weak self] in await self?.mayRead($0) ?? false }
            talkNow = t
            tidyUp = Task { [weak self] in
                while !Task.isCancelled, let t = self?.talkNow, Date().timeIntervalSince(t.lastUsed) < Self.forgetAfter { try? await Task.sleep(for: .seconds(30)) }
                if !Task.isCancelled { self?.forget() }
            }
        } catch { Log.error("[assistant] didn't start: \(error)") }
    }

    /// Ends the conversation with Claude. Nothing of it is kept.
    func forget() {
        tidyUp?.cancel(); tidyUp = nil
        talkNow?.close(); talkNow = nil
        known = ""; shown = []; agreed = []; meanwhile = []
        seen = [:]; seenPage = nil; pictured = nil
    }

    private func remember(_ s: String) { known = String((known + "\n" + s).suffix(400_000)) }

    /// What it's told besides your words: the time, which app or site is in front, and what was done in between.
    static func note(place: Place, meanwhile: [String], now: Date = Date()) -> String {
        var n = now.formatted(date: .complete, time: .shortened)
        if let h = Place.host(place.url), place.browserInFront { n += ". In front: \(place.app ?? "the browser"), \(h)" } else if let a = place.app { n += ". In front: \(a)" }
        if !meanwhile.isEmpty { n += ". Just done by Tether: " + meanwhile.suffix(5).joined(separator: "; ") }
        return "[\(n)]"
    }

    private func think(_ c: String) async {
        warm()
        guard let t = talkNow else { return finish("Claude Code didn't start. Try again.") }
        if !TopBar.shared.isShown, let model { TopBar.shared.show(model, small: true, passing: true); watch() }
        BubbleController.shared.dismiss(kind: .control)
        let card = AnswerCard.shared, start = Date()
        card.begin(c)
        remember(c); asked = c
        thinking = true; acted = false
        let alive = Task { [voice] in while !Task.isCancelled { voice.keepAlive(); try? await Task.sleep(for: .seconds(5)) } }
        defer { alive.cancel(); thinking = false }
        let note = Self.note(place: place, meanwhile: meanwhile)
        meanwhile = []
        do {
            let answer = try await t.ask(note + "\n" + c)
            // "Make it shorter" and "again" are about the answer now, not about the last thing Tether did.
            place.last = []
            card.finish(answer, brief: acted && answer.count < 100 && !answer.contains("?"))
            Log.info(String(format: "[assistant] answered in %.1fs", Date().timeIntervalSince(start)))
        } catch let p as AssistantTalk.Problem {
            Log.error("[assistant] no answer after \(Int(Date().timeIntervalSince(start)))s\(p.raw.isEmpty ? "" : ": " + p.raw)")
            var words = p.words
            if p.signedOut {
                // The next question starts a fresh Claude Code, which reads the sign-in again.
                if talkNow === t { forget() }
                if await model?.assistant.reallySignedOut() == false { words = "You're signed in, but Claude turned this down. Ask again. It said: " + p.raw }
            }
            card.fail(words)
        } catch { card.stopped() }
    }

    @MainActor private final class Answer {
        var waiting: CheckedContinuation<Bool, Never>?
        func give(_ yes: Bool) { waiting?.resume(returning: yes); waiting = nil }
    }

    private func say(_ text: String, for title: String = "Tether is doing this") {
        if thinking { return AnswerCard.shared.doing(text.trimmingCharacters(in: CharacterSet(charactersIn: "…"))) }
        BubbleController.shared.show(Bubble(kind: .control, title: title, message: text, actions: [
            BubbleAction(label: "Stop") { [weak self] in self?.stop(byUser: true) },
        ], seconds: 20))
    }

    private func finish(_ text: String, good: Bool = false) {
        BubbleController.shared.show(Bubble(kind: good ? .praise : .info, title: "Tether", message: text, seconds: good ? 2 : 6))
        if !good { model?.event("Control: \(text)") }
    }

    // MARK: On its own

    static let backAfter: TimeInterval = 20

    private var clock: BackClock?

    func canGoBack(to work: ActivitySnapshot) -> Bool { GoBack.isPossible(work, from: model?.monitor.current) }

    /// After a nudge: if you're still on something else in 20 seconds, takes you back to your work.
    /// Nil if it won't, so the nudge doesn't promise it.
    func takeBackSoon(to work: ActivitySnapshot) -> BackClock? {
        // With VoiceOver nobody may have heard the countdown yet, and behind another bar nobody sees it.
        guard level == .auto, !busy, !NSWorkspace.shared.isVoiceOverEnabled, !BubbleController.shared.isHeld, let off = model?.monitor.current, canGoBack(to: work) else { return nil }
        stayHere()
        let end = Date().addingTimeInterval(Self.backAfter), c = BackClock(at: end)
        clock = c
        goingBack = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, let model else { return }
                let last = model.focus.timeline.last, now = model.monitor.current
                let look = GoBack.Look(work: work, off: off, now: now, verdict: last?.snapshot.contextKey == now?.contextKey ? last?.call : nil,
                                       left: end.timeIntervalSinceNow, idle: ActivityMonitor.idleSeconds, typed: CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown), locked: Self.isLocked, allowed: level == .auto && !model.focus.onBreak)
                switch GoBack.next(look) {
                case .wait: continue
                case .stop(let why):
                    Log.info("[control] not going back: \(why)")
                    stayHere(c)
                    return BubbleController.shared.dismiss(kind: .nudge)
                case .go:
                    goingBack = nil; clock = nil
                    return goBack(to: work, why: "you were off task")
                }
            }
        }
        return c
    }

    /// Locked, or the screen is off.
    private static var isLocked: Bool {
        CGDisplayIsAsleep(CGMainDisplayID()) != 0 || (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
    }

    /// Back to the window, tab or document you were working in.
    func goBack(to work: ActivitySnapshot?, why: String = "asked for") {
        guard let work else { return finish("I haven't seen you working on anything yet.") }
        let off = model?.monitor.current
        Log.info("[control] \(why): back to \(work.appName)")
        BubbleController.shared.dismiss(kind: .nudge)
        // Claude is working on something for you: go there without stopping it.
        if thinking {
            stayHere()
            Task { [weak self] in
                switch await GoBack.go(to: work, from: off) {
                case .back: break
                case .note(let n), .problem(let n): self?.model?.event(n)
                }
            }
            return
        }
        later = []
        begin { [weak self] in
            guard let self else { return }
            place.last = []
            var note: String?
            let did = await step(.bringBack(work.pid, work.appName), by: {
                switch await GoBack.go(to: work, from: off) {
                case .back: return .done
                case .note(let n): note = n; return .done
                case .problem(let p): return .problem(p)
                }
            })
            if Task.isCancelled { return }
            if case .problem(let p) = did { finish(p) } else { finish(note ?? "Back to \(work.appName).", good: note == nil) }
        }
    }

    /// Calls off the countdown. With a clock: only that one.
    func stayHere(_ only: BackClock? = nil) {
        guard only == nil || only === clock else { return }
        goingBack?.cancel(); goingBack = nil
        if only == nil { clock?.at = nil }   // the bar stays for an answer; otherwise it's gone already
        clock = nil
    }
}

/// The part that touches the Mac: Accessibility for buttons, keyboard and mouse events for the rest.
enum Hands {
    /// Written on every event Tether makes.
    static let mark: Int64 = 0x54455448

    enum Outcome { case done, problem(String), check(String) }

    @MainActor static func perform(_ a: ControlAction, front: pid_t?, browser: String? = nil, model: AppModel?) async -> Outcome {
        func result(_ ok: Bool, _ otherwise: String) -> Outcome { ok ? .done : .problem(otherwise) }
        switch a {
        case .openApp(let name):
            guard let app = Installed.app(named: name) else {
                // "Open my lab report" is a document, not an app.
                if let file = await Files.best(name) { return result(NSWorkspace.shared.open(file), "\(file.lastPathComponent) didn't open.") }
                return .problem("I couldn't find an app or a file called \(name).")
            }
            do { _ = try await NSWorkspace.shared.openApplication(at: app.url, configuration: .init()); return .done } catch { return .problem("\(name) didn't open.") }
        case .openFile(let u):
            return result(FileManager.default.fileExists(atPath: u.path) && NSWorkspace.shared.open(u), "\(u.lastPathComponent) didn't open.")
        case .terminal(let c):
            if case .problem(let p) = await Shell.run(c, wait: 20).end { return .problem(p) }
            return .done
        case .command(let c):
            if case .problem(let p) = await Background.run(c, wait: 20).end { return .problem(p) }
            return .done
        case .openURL(let url):
            // In the browser you picked, or the one you're using, which may not be the one links open in.
            if let b = Browser.preferred ?? browser, let app = Browser.appURL(b),
               (try? await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init())) != nil { return .done }
            return result(NSWorkspace.shared.open(url), "The page didn't open.")
        case .goTo(let url):
            if let b = browser, await Browser.go(to: url, in: b) { return .done }
            return await perform(.openURL(url), front: front, browser: browser, model: model)
        case .showTab(let name, let url, let orOpen):
            if let b = Browser.preferred ?? browser ?? Browser.usual, await Browser.showTab(for: url, in: b) { return .done }
            return orOpen ? await perform(.openURL(url), front: front, browser: browser, model: model) : .problem("\(name) isn't open.")
        case .closeTab:
            guard let b = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, Browser.isKnown(b) else { return result(quick(.press(KeyPress(code: 13, flags: .maskCommand, words: "⌘W"))), "That didn't work.") }
            return result(await Browser.closeTab(in: b), "I couldn't close that tab.")
        case .openResult(let n):
            guard let front, let b = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, Browser.isKnown(b) else { return .problem("Open a search in your browser first.") }
            // The page may still be loading.
            let end = Date().addingTimeInterval(6)
            while Date() < end, !Task.isCancelled {
                let page = await Browser.currentURL(b)
                let found = await Task.detached(priority: .userInitiated) { Buttons.results(in: front, page: page) }.value
                if found.count >= n { return result(await Browser.go(to: found[n - 1], in: b), "The page didn't open.") }
                try? await Task.sleep(for: .milliseconds(300))
            }
            return .problem("I can't see that many results on this page.")
        case .quitApp(let name):
            let l = name.lowercased()
            guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.activationPolicy == .regular && ($0.localizedName?.lowercased() == l || $0.localizedName?.lowercased().hasSuffix(" " + l) == true) })
            else { return .problem("\(name) isn't open.") }
            return result(app.terminate(), "\(name) wouldn't quit.")
        case .bringBack(let pid, let name):
            let app = NSRunningApplication(processIdentifier: pid)
            let to = ActivitySnapshot(appName: name, bundleID: app?.bundleIdentifier ?? Installed.app(named: name).flatMap { Bundle(url: $0.url)?.bundleIdentifier }, pid: pid, windowTitle: nil, url: nil, date: Date())
            if case .problem(let p) = await GoBack.go(to: to, from: nil) { return .problem(p) }
            return .done
        case .remind(let title, let due):
            guard let model, model.reminders.hasReminderAccess else { return .problem("Tether has no access to Reminders.") }
            model.reminders.add(title: title, due: due, source: "you")
            return .done
        case .type(let text):
            let app = NSWorkspace.shared.frontmostApplication, inTerminal = ControlRules.terminals.contains(app?.bundleIdentifier ?? "")
            // A line break typed as Return would send a message halfway through.
            let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
            let likeWeb = Browser.isBrowser(app?.bundleIdentifier) || isWebApp(app)
            if lines.count > 1, !inTerminal, !likeWeb, let front, await Task.detached(operation: { Buttons.insert(lines.joined(separator: "\n"), in: front) }).value { return .done }
            // In small pieces, so a password box or Stop halfway through still counts.
            for piece in lines.enumerated().flatMap({ i, l in (i == 0 ? [] : ["\n"]) + pieces(of: l) }) {
                if Task.isCancelled { return .done }
                if IsSecureEventInputEnabled() { return .problem("That's a password box; I don't type in those.") }
                if NSWorkspace.shared.frontmostApplication?.processIdentifier != front { return .problem("You switched apps, so I stopped typing.") }
                if piece == "\n" { _ = quick(.press(KeyPress(code: 36, flags: inTerminal ? [] : likeWeb ? .maskShift : .maskAlternate, words: "a new line"))) } else { typeOut(piece) }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return .done
        case .click(let label):
            return await press(label, in: front, sure: false)
        case .point(let label):
            guard let front else { return .problem("No app is in front.") }
            let r = await Task.detached(priority: .userInitiated) { Buttons.press(label, in: front, sure: true, onlyShow: true) }.value
            if case .missing(let names) = r, Brain.isAvailable, !names.isEmpty, let pick = try? await ControlPlanner.pick(label, from: names) {
                return await Task.detached { Buttons.press(pick, in: front, sure: true, onlyShow: true) }.value.outcome
            }
            return r.outcome
        case .minimize, .closeWindow, .fullScreen:
            guard let front else { return .problem("No app is in front.") }
            return result(Buttons.window(a, pid: front), "This window can't do that.")
        default:
            return result(quick(a), "That didn't work.")
        }
    }

    /// Presses the button by name. If nothing has that name, the on-device model picks from the names in the
    /// window, and you're shown the one it means before it's pressed.
    static func press(_ label: String, in front: pid_t?, sure: Bool) async -> Outcome {
        guard let front else { return .problem("No app is in front.") }
        let first = await Task.detached(priority: .userInitiated) { Buttons.press(label, in: front, sure: sure) }.value
        guard case .missing(let names) = first else { return first.outcome }
        if !sure, Brain.isAvailable, !names.isEmpty, let pick = try? await ControlPlanner.pick(label, from: names) { return .check(pick) }
        return .problem("I can't see “\(label)” in this window.")
    }

    /// Things that take no time.
    @MainActor static func quick(_ a: ControlAction) -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        switch a {
        case .press(let k):
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: k.code, keyDown: down) else { return false }
                e.flags = k.flags
                post(e)
            }
            return true
        case .scroll(let lines):
            guard let e = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1, wheel1: Int32(lines), wheel2: 0, wheel3: 0) else { return false }
            post(e)
            return true
        case .media(let m):
            for down in [true, false] {
                let flags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
                NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                   subtype: 8, data1: (m.rawValue << 16) | ((down ? 0xA : 0xB) << 8), data2: -1).flatMap(\.cgEvent).map(post)
            }
            return true
        case .movePointer(let dx, let dy):
            guard let here = CGEvent(source: nil)?.location else { return false }
            let to = keptOnScreen(CGPoint(x: here.x + dx, y: here.y + dy), from: here, screens: displays())
            CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: to, mouseButton: .left).map(post)
            return true
        case .clickHere:
            guard let here = CGEvent(source: nil)?.location else { return false }
            click(at: here)
            return true
        default: return false
        }
    }

    static func post(_ e: CGEvent) {
        e.setIntegerValueField(.eventSourceUserData, value: mark)
        e.post(tap: .cghidEventTap)
    }

    /// Moves the pointer there so you can follow along: quick, slowing down at the end.
    static func glide(to p: CGPoint) {
        guard let from = CGEvent(source: nil)?.location else { return }
        let steps = min(max(Int(hypot(p.x - from.x, p.y - from.y) / 50), 4), 18)
        for i in 1...steps {
            let t = 1 - pow(1 - Double(i) / Double(steps), 3)
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: from.x + (p.x - from.x) * t, y: from.y + (p.y - from.y) * t), mouseButton: .left).map(post)
            usleep(9000)
        }
    }

    /// Clicks only if that app is what's on top there, so a click never lands on a question that just popped up over it.
    static func click(at p: CGPoint, in pid: pid_t) -> Bool {
        guard owner(at: p) == pid else { return false }
        // Tether's own bar may be in the way: it lets this click through.
        func aside() -> Bool { MainActor.assumeIsolated { TopStack.stepAside(at: p) } }
        if Thread.isMainThread ? aside() : DispatchQueue.main.sync(execute: aside) { usleep(60_000) }
        click(at: p)
        return true
    }

    /// The app whose window is on top at this spot, leaving out Tether's own bars.
    static func owner(at p: CGPoint) -> pid_t? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in windows {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(), let layer = w[kCGWindowLayer as String] as? Int, (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), r.contains(p) else { continue }
            // The Dock and the menu bar have see-through windows across the whole screen.
            let asks = ControlRules.system.contains(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "")
            if (0..<20).contains(layer) || layer == 101 || asks { return pid }
        }
        return nil
    }

    static func click(at p: CGPoint) {
        for t in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left).map(post)
        }
    }

    /// Apps that are web pages inside, like Slack and Discord.
    static func isWebApp(_ a: NSRunningApplication?) -> Bool {
        a?.bundleURL.map { FileManager.default.fileExists(atPath: $0.appending(path: "Contents/Frameworks/Electron Framework.framework").path) } ?? false
    }

    static func pieces(of text: String, size: Int = 12) -> [String] {
        var out: [String] = [], now = ""
        for c in text { now.append(c); if now.utf16.count >= size { out.append(now); now = "" } }
        return now.isEmpty ? out : out + [now]
    }

    private static func typeOut(_ s: String) {
        let units = Array(s.utf16)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
            e.flags = []
            e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            post(e)
        }
    }

    static func displays() -> [CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8), n: UInt32 = 0
        CGGetActiveDisplayList(8, &ids, &n)
        return ids.prefix(Int(n)).map(CGDisplayBounds)
    }

    /// The pointer may cross onto another screen but never leave them all.
    static func keptOnScreen(_ p: CGPoint, from: CGPoint, screens: [CGRect]) -> CGPoint {
        if screens.contains(where: { $0.contains(p) }) { return p }
        guard let s = screens.first(where: { $0.contains(from) }) ?? screens.first else { return p }
        return CGPoint(x: min(max(p.x, s.minX), s.maxX - 1), y: min(max(p.y, s.minY), s.maxY - 1))
    }

    static func inPasswordBox(_ pid: pid_t?) async -> Bool {
        if IsSecureEventInputEnabled() { return true }
        guard let pid else { return false }
        return await Task.detached {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 1)
            guard let focused: AXUIElement = Buttons.value(app, kAXFocusedUIElementAttribute) else { return false }
            return (Buttons.value(focused, kAXSubroleAttribute) as String?) == kAXSecureTextFieldSubrole
        }.value
    }
}

/// Finds buttons, links and menu items by the name you see on them.
enum Buttons {
    static func value<T>(_ e: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success, let v else { return nil }
        if T.self == AXUIElement.self { return CFGetTypeID(v) == AXUIElementGetTypeID() ? (v as! T) : nil }
        return v as? T
    }

    static let pressable: Set<String> = [kAXButtonRole, "AXLink", kAXMenuItemRole, kAXMenuBarItemRole, kAXCheckBoxRole, kAXRadioButtonRole,
                                         kAXPopUpButtonRole, kAXMenuButtonRole, kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXTab", kAXDisclosureTriangleRole]

    /// 3 = the exact name, 2 = starts with it, 1 = contains it as whole words, 0 = no.
    static func score(_ label: String, _ want: String) -> Int {
        let l = MemoryGate.tokens(label), w = MemoryGate.tokens(want)
        guard !l.isEmpty, !w.isEmpty, l.count <= 14 else { return 0 }
        if l == w { return 3 }
        if Array(l.prefix(w.count)) == w { return 2 }
        return l.indices.contains { Array(l[$0...].prefix(w.count)) == w } ? 1 : 0
    }

    /// Which one is meant, given the scores. Several equally good matches with different names: don't guess.
    static func choose(_ found: [(label: String, score: Int)]) -> (index: Int?, problem: String?) {
        guard let best = found.map(\.score).max(), best > 0 else { return (nil, nil) }
        let top = found.indices.filter { found[$0].score == best }
        let names = Set(top.map { MemoryGate.tokens(found[$0].label) })
        return names.count == 1 ? (top[0], nil) : (nil, "I see \(names.count) things like that. Say more of the name.")
    }

    enum Pressed {
        case done, problem(String), check(String), missing([String])
        var outcome: Hands.Outcome {
            switch self {
            case .done: .done
            case .problem(let p): .problem(p)
            case .check(let l): .check(l)
            case .missing: .problem("I can't see that in this window.")
            }
        }
    }

    /// `sure`: you've already said yes to this exact button.
    static func press(_ want: String, in pid: pid_t, sure: Bool, onlyShow: Bool = false) -> Pressed {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        // Electron apps only describe their buttons after being asked to.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let window: AXUIElement? = value(app, kAXFocusedWindowAttribute)
        let menu: AXUIElement? = value(app, kAXMenuBarAttribute)
        var inWindow: [String] = []
        for root in [window, menu].compactMap({ $0 }) {
            let (found, names) = search(root, want)
            if inWindow.isEmpty { inWindow = names }
            let pick = choose(found.map { ($0.label, $0.score) })
            if let problem = pick.problem { return .problem(problem) }
            guard let i = pick.index else { continue }
            let e = found[i].element
            // The button's real name can be more serious than what was asked for: "Next" vs "Next: place order".
            if !sure, case .ask = ControlRules.verdict(.click(found[i].label), front: nil, secureField: false),
               case .fine = ControlRules.verdict(.click(want), front: nil, secureField: false) { return .check(String(found[i].label.prefix(80))) }
            // Follow along: the pointer goes there and it's circled. Closed menus have no place on the screen.
            if let f = frame(of: e), f.width > 1, f.height > 1, Hands.displays().contains(where: { $0.contains(CGPoint(x: f.midX, y: f.midY)) }) {
                Task { @MainActor in CircleMark.show(f, seconds: onlyShow ? 5 : 0.9) }
                Hands.glide(to: CGPoint(x: f.midX, y: f.midY))
                if onlyShow { return .done }
            } else if onlyShow { return .problem("“\(want)” is in the menus at the top, under a menu that's closed.") }
            return use(e) ? .done : .problem("“\(want)” is there, but it can't be clicked.")
        }
        return .missing(inWindow)
    }

    private static func use(_ e: AXUIElement) -> Bool {
        if AXUIElementPerformAction(e, kAXPressAction as CFString) == .success { return true }
        if AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success { return true }
        var pid: pid_t = 0
        guard let f = frame(of: e), f.width > 1, AXUIElementGetPid(e, &pid) == .success else { return false }
        return Hands.click(at: CGPoint(x: f.midX, y: f.midY), in: pid)
    }

    /// Presses exactly this one, or puts the cursor in it if it's a text box.
    static func act(on e: AXUIElement, name: String, isRow: Bool) -> Hands.Outcome {
        AXUIElementSetMessagingTimeout(e, 1)
        AXUIElementPerformAction(e, "AXScrollToVisible" as CFString)
        if let f = frame(of: e), f.width > 1, f.height > 1, Hands.displays().contains(where: { $0.contains(CGPoint(x: f.midX, y: f.midY)) }) {
            Task { @MainActor in CircleMark.show(f, seconds: 0.9) }
            Hands.glide(to: CGPoint(x: f.midX, y: f.midY))
            if isRow {
                if AXUIElementSetAttributeValue(e, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success { return .done }
                return use(e) ? .done : .problem("“\(name)” is there, but it can't be clicked.")
            }
        }
        if Outline.fields.contains(value(e, kAXRoleAttribute) ?? ""), AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success { return .done }
        return use(e) ? .done : .problem((name.isEmpty ? "It" : "“\(name)”") + " is there, but it can't be clicked.")
    }

    /// Puts text with several lines in at the cursor without pressing any keys. False if the app can't do that.
    static func insert(_ text: String, in pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 2)
        guard !IsSecureEventInputEnabled(), let f: AXUIElement = value(app, kAXFocusedUIElementAttribute), !Outline.isSecure(f) else { return false }
        var can: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(f, kAXSelectedTextAttribute as CFString, &can) == .success, can.boolValue else { return false }
        let before: String? = value(f, kAXValueAttribute)
        guard AXUIElementSetAttributeValue(f, kAXSelectedTextAttribute as CFString, text as CFString) == .success else { return false }
        let after: String? = value(f, kAXValueAttribute)
        return before != after   // some apps say yes and do nothing
    }

    /// The results of a YouTube or Google search, in order, without ads.
    static func results(in pid: pid_t, page: URL?) -> [URL] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        for a in ["AXManualAccessibility", "AXEnhancedUserInterface"] { AXUIElementSetAttributeValue(app, a as CFString, kCFBooleanTrue) }
        guard let window: AXUIElement = value(app, kAXFocusedWindowAttribute) else { return [] }
        // Down each branch in turn, so they come in the order of the page.
        var stack = [window], seen = 0, links = 0, out: [URL] = []
        let end = Date().addingTimeInterval(3)
        while let e = stack.popLast(), seen < 12000, out.count < 5, Date() < end {
            seen += 1
            if (value(e, kAXRoleAttribute) as String?) == "AXLink", let u: URL = value(e, kAXURLAttribute) {
                links += 1
                let title: String = value(e, kAXTitleAttribute) ?? ""
                // An ad's button on YouTube just says "Watch".
                if let clean = result(u, page: page), !out.contains(clean), title != "Watch", clean.host()?.contains("youtu") == true || hasHeading(e) { out.append(clean) }
            }
            if let kids: [AXUIElement] = value(e, kAXChildrenAttribute) { stack += kids.reversed() }
        }
        if out.isEmpty { Log.info("[control] no results among \(links) links in \(seen) parts of the window") }
        return out
    }

    /// Whether a link on a search page is one of its results.
    static func result(_ u: URL, page: URL?) -> URL? {
        guard ["http", "https"].contains(u.scheme ?? ""), let host = Place.host(u) else { return nil }
        switch Place.host(page) {
        case "youtube.com":
            guard host == "youtube.com", u.path() == "/watch", let v = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "v" })?.value else { return nil }
            return URL(string: "https://www.youtube.com/watch?v=\(v)")
        case "google.com":
            return host == "google.com" || host.hasSuffix(".google.com") || host.contains("googleadservices") || host.contains("doubleclick") ? nil : u
        default: return nil
        }
    }

    private static func hasHeading(_ e: AXUIElement, depth: Int = 0) -> Bool {
        let kids: [AXUIElement] = value(e, kAXChildrenAttribute) ?? []
        return kids.prefix(6).contains { (value($0, kAXRoleAttribute) as String?) == "AXHeading" || depth < 2 && hasHeading($0, depth: depth + 1) }
    }

    private static func search(_ root: AXUIElement, _ want: String) -> (found: [(element: AXUIElement, label: String, score: Int)], names: [String]) {
        var queue = [root], next = 0, out: [(AXUIElement, String, Int)] = [], names: [String] = []
        let end = Date().addingTimeInterval(4)
        while next < queue.count, next < 6000, Date() < end {
            let e = queue[next]
            next += 1
            if let role: String = value(e, kAXRoleAttribute), pressable.contains(role) {
                let titles: [String] = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXPlaceholderValueAttribute].compactMap { value(e, $0) }
                var label = titles.first { !$0.isEmpty } ?? ""
                if label.isEmpty { label = textInside(e) }
                let s = score(label, want)
                if !label.isEmpty, label.count <= 60, names.count < 60, !names.contains(label) { names.append(label) }
                let on: Bool? = value(e, kAXEnabledAttribute)
                if s > 0, on ?? true { out.append((e, label, s)) }
            }
            if let kids: [AXUIElement] = value(e, kAXChildrenAttribute) { queue += kids }
        }
        return (out, names)
    }

    /// Web links and buttons often keep their words in a text inside them.
    private static func textInside(_ e: AXUIElement) -> String {
        let kids: [AXUIElement] = value(e, kAXChildrenAttribute) ?? []
        return kids.prefix(4).compactMap { k -> String? in value(k, kAXValueAttribute) ?? value(k, kAXTitleAttribute) }.joined(separator: " ")
    }

    static func frame(of e: AXUIElement) -> CGRect? {
        guard let p: AXValue = value(e, kAXPositionAttribute), let s: AXValue = value(e, kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p, .cgPoint, &point); AXValueGetValue(s, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    static func window(_ a: ControlAction, pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        guard let w: AXUIElement = value(app, kAXFocusedWindowAttribute) else { return false }
        switch a {
        case .minimize: return AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success
        case .fullScreen: return AXUIElementSetAttributeValue(w, "AXFullScreen" as CFString, kCFBooleanTrue) == .success
        case .closeWindow:
            guard let b: AXUIElement = value(w, kAXCloseButtonAttribute) else { return false }
            return AXUIElementPerformAction(b, kAXPressAction as CFString) == .success
        default: return false
        }
    }
}

/// ⌃⌥T from anywhere.
final class HotKey {
    static let words = "⌃⌥T"
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let run: () -> Void

    init?(_ run: @escaping () -> Void) {
        self.run = run
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, me in
            guard let me else { return noErr }
            let key = Unmanaged<HotKey>.fromOpaque(me).takeUnretainedValue()
            DispatchQueue.main.async { key.run() }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        let id = EventHotKeyID(signature: OSType(0x54455448), id: 1)
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_T), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &ref)
        if status != noErr { Log.error("[control] \(Self.words) is taken by another app (\(status))"); return nil }
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }
}

// MARK: - The box you type in

/// A glass box in the middle of the screen: type what you want done and press Return.
@MainActor
enum CommandBar {
    /// Takes the keyboard without making Tether the active app, so commands still go to the app you were in.
    final class KeyPanel: NSPanel {
        var onEscape: (() -> Void)?
        override var canBecomeKey: Bool { true }
        override func cancelOperation(_ sender: Any?) { onEscape?() }
        override func resignKey() { super.resignKey(); onEscape?() }
    }
}

// MARK: - Drawing on the screen

/// A circle around something on the screen. Clicks go straight through it.
@MainActor
enum CircleMark {
    private static var panel: NSPanel?

    /// `f` counts from the top left, as Accessibility gives it.
    static func show(_ f: CGRect, seconds: Double) {
        panel?.close()
        let r = f.insetBy(dx: -14, dy: -14), top = NSScreen.screens.first?.frame.maxY ?? 0
        let p = NSPanel(contentRect: NSRect(x: r.minX, y: top - r.maxY, width: r.width, height: r.height), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isReleasedWhenClosed = false
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.contentView = NSHostingView(rootView: Mark())
        p.orderFrontRegardless()
        panel = p
        Task { try? await Task.sleep(for: .seconds(seconds)); if panel === p { p.close(); panel = nil } }
    }

    static func hide() { panel?.close(); panel = nil }

    private struct Mark: View {
        @State private var drawn = false
        var body: some View {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .trim(from: 0, to: drawn ? 1 : 0)
                .stroke(Color(red: 0.72, green: 0.48, blue: 1), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .shadow(color: .purple.opacity(0.8), radius: 6)
                .padding(5)
                .onAppear { withAnimation(.easeOut(duration: 0.3)) { drawn = true } }
        }
    }
}
