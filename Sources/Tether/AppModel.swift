import AppKit
import ApplicationServices
import SwiftUI
import Contacts

struct AddedReminder: Identifiable {
    let id = UUID()
    let title: String
    let due: Date?
    let hasTime: Bool
    let source: String
    let added: Date
}

/// Wires the watchers, the engines and the UI together.
@MainActor
final class AppModel: ObservableObject {
    @Published var isRunning = false
    @Published var mainTask: String?
    @Published var activity: String?
    @Published var call: FocusCall?
    @Published var focusSecondsToday: Double = 0
    @Published var reminderLog: [AddedReminder] = []
    @Published var events: [String] = []
    @Published var permissions = Permissions()
    @Published var status: String?
    /// Set when Tether can't read the screen, so the menu can say so.
    @Published var screenProblem: String?

    let monitor = ActivityMonitor()
    let focus = FocusEngine()
    let reminders = ReminderEngine()
    let memory = MemoryEngine()
    let control = ControlEngine()
    let assistant = Assistant()
    let ring = RingLink()
    let day: DayBook
    /// On a break until then.
    @Published var breakUntil: Date?
    /// The tutorial is on screen: its own practice nudge only.
    var quiet = false
    let tips = Tips(store: AppModel.isTest ? nil : .standard)
    let tutorial: Tutorial
    let missed = MissedTasks()
    let companion = Companion(store: AppModel.isTest ? nil : .standard)
    /// What the Tether window shows.
    @Published var tab = HomeTab.today
    private(set) lazy var notifier = ReminderNotifier(store: reminders.store)

    var currentURL: String? { monitor.current?.url }

    /// Only looking at screens or running checks: nothing is started or saved.
    nonisolated static let isTest = CommandLine.arguments.contains { ["--viewshot", "--bartest", "--mapdemo", "--fixtest", "--memtest", "--nudgetest", "--braincheck", "--voicetest", "--claudetest", "--ringtest"].contains($0) }

    init() {
        day = DayBook(file: Self.isTest ? nil : DayBook.usual)
        // Anyone who ran Tether before the tutorial existed already knows it.
        tutorial = Tutorial(store: Self.isTest ? nil : .standard, isNew: UserDefaults.standard.object(forKey: "running") == nil)
        if CommandLine.arguments.contains("--setup") { tutorial.restart() }
        focus.model = self
        tutorial.model = self
        if !Self.isTest {
            tutorial.list = .init(ready: { [reminders] in reminders.hasReminderAccess }, ask: { [reminders] in _ = await reminders.requestReminderAccess() },
                                  add: { [reminders] in reminders.addPractice(title: "Bring the battery") }, remove: { [reminders] in reminders.removePractice($0) })
            tutorial.tidyUp()
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak tutorial] _ in MainActor.assumeIsolated { tutorial?.quitting() } }
        }
        tips.model = self
        reminders.model = self
        memory.model = self
        control.model = self
        ring.model = self
        notifier.model = self
        Updater.shared.model = self
        monitor.onChange = { [weak self] snap in self?.focus.contextChanged(to: snap) }
        focusDay = Self.dayKey()
        if !Self.isTest { Self.repairFocusTotals() }
        focusSecondsToday = UserDefaults.standard.double(forKey: focusDay)
        refreshPermissions()
        PermissionHelper.shared.start(self)
        let mapDemo = CommandLine.arguments.contains("--mapdemo")
        if mapDemo { memory.loadSample(); tab = .map }
        else if !Self.isTest, UserDefaults.standard.object(forKey: "running") as? Bool ?? true { start() }
        else if !Self.isTest { startControl() }
        if CommandLine.arguments.contains("--demo") { runDemo() }
        if CommandLine.arguments.contains("--diag") { Task { await reminders.diagnose() } }
    }

    /// `open Tether.app --args --demo` shows each bubble once, for checking the UI.
    private func runDemo() {
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            mainTask = "Lab report"
            let front = NSWorkspace.shared.frontmostApplication
            showNudge(message: "Messages can wait. Your lab report is still open.", offApp: "Messages",
                      backTo: front.map { ActivitySnapshot(appName: $0.localizedName ?? "", bundleID: $0.bundleIdentifier,
                                                           pid: $0.processIdentifier, windowTitle: nil, url: nil, date: Date()) })
            try? await Task.sleep(for: .seconds(6))
            reminderAdded(title: "Bring Maya the slides", due: Calendar.current.date(byAdding: .hour, value: 14, to: Date()),
                          hasTime: true, source: "Messages · Maya")
            try? await Task.sleep(for: .seconds(4))
            if let front { GlowOverlay.flash(aroundWindowOf: front.processIdentifier) }
            showPraise(task: "Lab report")
        }
    }

    /// What you ask for yourself works while Tether is paused too.
    private func startControl() {
        control.start()
        assistant.onOff = { [weak self] in self?.control.forget() }
        assistant.start()
    }

    func start() {
        guard !isRunning else { return }
        monitor.start()
        focus.start()
        reminders.start()
        memory.start()
        notifier.start()
        startControl()
        ring.start()
        // Names are only needed for your Messages; new people meet that later.
        if !tutorial.isOn, reminders.messages.canRead, CNContactStore.authorizationStatus(for: .contacts) == .notDetermined { requestContacts() }
        if !tutorial.isOn { OpenAtLogin.firstTime() }
        isRunning = true
        UserDefaults.standard.set(true, forKey: "running")
        event("Watching. \(Brain.status).")
    }

    func stop() {
        monitor.stop()
        focus.stop()
        reminders.stop()
        memory.stop()
        notifier.stop()
        control.stop()
        status = nil
        isRunning = false
        call = nil
        if breakUntil != nil { breakUntil = nil; focus.endBreak(look: false) }
        UserDefaults.standard.set(false, forKey: "running")
        event("Paused")
    }

    // MARK: From the engines

    func event(_ text: String) {
        let f = DateFormatter()
        f.dateFormat = "h:mm"
        events.insert("\(f.string(from: Date()))  \(text)", at: 0)
        if events.count > 40 { events.removeLast() }
        Log.info(text)
    }

    func focusUpdate(task: String?, activity: String?, call: FocusCall?) {
        mainTask = task
        if let activity { self.activity = activity }
        self.call = call
    }

    /// Instant: show what's in front the moment you switch, before any AI runs.
    func showScreen(_ snap: ActivitySnapshot) {
        var text = snap.appName
        if let t = ContextDetection.normalize(snap.windowTitle) { text += " — " + String(t.prefix(60)) }
        activity = text
    }

    func focusTick(onTask: Bool, seconds: Double) {
        day.newDay()
        let today = Self.dayKey()
        if today != focusDay {   // midnight passed while Tether was running: a new day starts at zero
            focusDay = today
            focusSecondsToday = 0
        }
        guard onTask else { return }
        focusSecondsToday = max(0, focusSecondsToday + seconds)
        if !Self.isTest { UserDefaults.standard.set(focusSecondsToday, forKey: focusDay) }
    }

    // MARK: Breaks and names

    nonisolated static let breakMinutes = 10

    func takeBreak(minutes: Int = AppModel.breakMinutes) {
        control.stayHere()
        let until = Date().addingTimeInterval(Double(minutes) * 60)
        focus.startBreak(until: until)
        breakUntil = until
        BubbleController.shared.dismiss(kind: .nudge)
        event("Break until \(until.formatted(date: .omitted, time: .shortened))")
    }

    func endBreak() {
        guard breakUntil != nil || focus.snoozedUntil != nil else { return }
        breakUntil = nil
        focus.endBreak()
        event("Break over")
    }

    func breakTick(seconds: Double) { day.add(DayLog.breakName, key: "break", rest: true, seconds: seconds) }

    /// Answers “Not right?”. Returns what to say back.
    func correct(to name: String) -> String {
        if breakUntil != nil { endBreak() }
        let doc = focus.subject
        let kept = focus.correct(to: name)
        event("You're working on: \(name)")
        return NotRight.thanks(name, document: doc, kept: kept)
    }

    var wrongGuessChoices: [String] { NotRight.choices(day: day.log, current: mainTask, document: focus.subject) }

    /// `about` is the page you drifted to; nil for the test nudge in Settings, which can't teach Tether anything.
    func showNudge(message: String, offApp: String, backTo: ActivitySnapshot?, about page: ActivitySnapshot? = nil) {
        event("Nudged: \(message)")
        BubbleController.shared.show(nudge(message, backTo: backTo, about: page, level: control.level))
    }

    /// Four buttons at most. The page and the task are the ones of this moment: by the time you answer, both may be others.
    func nudge(_ message: String, backTo: ActivitySnapshot?, about page: ActivitySnapshot?, level: ControlEngine.Level) -> Bubble {
        let clock = level == .auto ? backTo.flatMap { control.takeBackSoon(to: $0) } : nil
        let target = backTo.flatMap { control.canGoBack(to: $0) ? $0 : nil }
        return nudge(message, target: target, clock: clock, about: page)
    }

    func nudge(_ message: String, target: ActivitySnapshot?, clock: BackClock?, about page: ActivitySnapshot?) -> Bubble {
        let task = mainTask
        var actions: [BubbleAction] = []
        if let clock {
            actions.append(BubbleAction(label: "Stay here", primary: true) { [weak self] in self?.control.stayHere(clock) })
        } else if let target {
            actions.append(BubbleAction(label: "Back to it", primary: true) { [weak self] in self?.control.goBack(to: target) })
        }
        if let page, let task {
            actions.append(BubbleAction(label: "It's for \(NotRight.short(task))") { [weak self] in
                if let b = self?.answer(task, about: page) { BubbleController.shared.show(b) }
            })
            actions.append(BubbleAction(label: "Something else…", keeps: true) { [weak self] in self?.askWhat(about: page, not: task) })
        }
        actions.append(BubbleAction(label: "\(Self.breakMinutes) min break") { [weak self] in self?.takeBreak() })
        return Bubble(kind: .nudge, title: task.map { "Focus · \($0)" } ?? "Focus", message: message, actions: actions, seconds: 20, onClose: { [weak self] in if let clock { self?.control.stayHere(clock) } }, back: clock, note: quiet || page == nil ? nil : tips.nudgeLine())
    }

    private func askWhat(about page: ActivitySnapshot, not task: String) {
        control.stayHere()
        // A chat's or front page's own title isn't what you're doing there.
        let names = NotRight.choices(day: day.log, current: task, document: PageLinks.isGeneral(page) ? nil : page)
        BubbleController.shared.ask(BubbleAsk(choices: Array(names.prefix(3))) { [weak self] in
            if let b = self?.answer($0, about: page, switching: true) { BubbleController.shared.show(b) }
        })
    }

    /// The page is for this task; with `switching` you're on that task now too. Returns what to say back, with Undo.
    func answer(_ task: String, about page: ActivitySnapshot, switching: Bool = false, now: Date = Date()) -> Bubble {
        control.stayHere()
        focus.noticeReturn()
        let before = focus.before(page), pause = breakUntil
        if pause != nil { endBreak() }
        let kept = focus.link(page, to: task, switching: switching, now: now)
        event("Learned: \(PageLinks.place(page)) is for \(task)")
        return Bubble(kind: .info, title: "Focus · \(task)", message: NotRight.linked(page, to: task, kept: kept), actions: [BubbleAction(label: "Undo") { [weak self] in
            guard let self else { return }
            if let pause, pause > Date(), breakUntil == nil { focus.startBreak(until: pause); breakUntil = pause }
            focus.undo(before, task: task)
            event("Undone")
        }], seconds: 8)
    }

    /// The last window you were working in, back in front.
    func backToWork() {
        control.goBack(to: focus.workBefore(monitor.current))
    }

    /// What Tether is doing right now, shown live in the menu.
    func setStatus(_ text: String?) { status = text }

    func showAdvice(_ text: String) {
        guard !quiet, breakUntil == nil else { return }
        event("Tip: \(text)")
        BubbleController.shared.show(Bubble(kind: .advice, title: "Tether tip", message: text, seconds: 9))
    }

    func showPraise(task: String?) {
        guard !quiet else { return }
        event("Back on task")
        if BubbleController.shared.isAsking { return }   // you're typing in that bar
        BubbleController.shared.dismiss(kind: .nudge)   // its countdown is over
        BubbleController.shared.show(Bubble(kind: .praise, title: "Back on track",
                                            message: task.map { "Nice — back to \($0)." } ?? "Nice, you're back.", seconds: 4))
    }

    func reminderAdded(title: String, due: Date?, hasTime: Bool, source: String) {
        let r = AddedReminder(title: title, due: due, hasTime: hasTime, source: source, added: Date())
        reminderLog.insert(r, at: 0)
        memory.observe("Reminder Tether added for the user: \(title)" + (due.map { " (due \($0.formatted()))" } ?? "") + " from \(source)")
        if reminderLog.count > 20 { reminderLog.removeLast() }
        event("Reminder added: \(title)")
        var message = title
        if let due { message += "\n" + due.formatted(date: .abbreviated, time: hasTime ? .shortened : .omitted) }
        var actions = [BubbleAction(label: "Open Reminders") { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Reminders.app")) }]
        if source != "you", let tip = tips.take(.firstPromise) {
            message += "\n" + tip
            // The moment these two are worth something.
            if !permissions.fullDisk { actions.append(BubbleAction(label: "Read my Messages too") { [weak self] in self?.openSettings("Privacy_AllFiles") }) }
            else if !permissions.contacts { actions.append(BubbleAction(label: "Use people's names") { [weak self] in self?.requestContacts() }) }
            actions.append(tips.off)
        }
        notifier.refresh()
        BubbleController.shared.show(Bubble(kind: .reminder, title: "Added to Reminders", message: message, actions: actions, seconds: actions.count > 1 ? 14 : 8))
    }

    // MARK: Permissions

    struct Permissions {
        var accessibility = false
        var screen = false
        var fullDisk = false
        var reminders = false
        var contacts = false
        var model = false
        var modelStatus = ""
        /// Why, when `model` is false.
        var missing = Brain.Missing.off
        var cantThink: Bool { !model && missing == .cant }
        var allGood: Bool { accessibility && screen && fullDisk && reminders && contacts && model }
    }

    /// Made-up permissions, for drawing screens.
    var pretending: Permissions?

    func refreshPermissions() {
        if let pretending { permissions = pretending; return }
        permissions = Permissions(
            accessibility: AXIsProcessTrusted(),
            screen: CGPreflightScreenCaptureAccess(),
            fullDisk: reminders.messages.canRead,
            reminders: reminders.hasReminderAccess,
            contacts: reminders.contacts.isAuthorized,
            model: Brain.isAvailable,
            modelStatus: Brain.status,
            missing: Brain.missing
        )
    }

    /// Something Tether could do if a permission were on. Asked in a bar, at most once a day.
    func askOnceADay(_ what: String, title: String, message: String, yes: String, _ run: @escaping (AppModel) -> Void) {
        let key = "askedFor-" + what, today = Self.dayKey()
        guard !quiet, UserDefaults.standard.string(forKey: key) != today else { return }
        UserDefaults.standard.set(today, forKey: key)
        BubbleController.shared.show(Bubble(kind: .info, title: title, message: message, actions: [
            BubbleAction(label: yes, primary: true) { [weak self] in if let self { run(self) } }, BubbleAction(label: "Not now") {}], seconds: 14))
    }

    // Each opens the right page of System Settings with a little guide next to it, or macOS's own pop-up.
    func requestAccessibility() { PermissionHelper.shared.turnOn(.ax) }
    func requestScreen() { PermissionHelper.shared.turnOn(.screen) }
    func requestReminders() { PermissionHelper.shared.turnOn(.reminders) }
    func requestContacts() { PermissionHelper.shared.turnOn(.contacts) }

    func openSettings(_ pane: String) {
        if let need = PermissionNeed.allCases.first(where: { $0.anchor == pane }) { PermissionHelper.shared.openSettings(need) } else { PermissionHelper.open(PermissionNeed.addresses(pane)) }
    }

    private var focusDay = ""

    nonisolated static func dayKey(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return "focusSeconds-" + f.string(from: date)
    }

    /// Up to 0.1.4 the total carried over midnight, so each day's number included the days before it.
    /// Once, take yesterday's running total back out of today's.
    private static func repairFocusTotals() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "focusTotalsRepaired") else { return }
        d.set(true, forKey: "focusTotalsRepaired")
        let today = d.double(forKey: dayKey()), before = d.double(forKey: dayKey(Date().addingTimeInterval(-86400)))
        if let fixed = repaired(today: today, yesterday: before) { d.set(fixed, forKey: dayKey()) }
    }

    nonisolated static func repaired(today: Double, yesterday: Double) -> Double? {
        yesterday > 0 && today >= yesterday ? today - yesterday : nil
    }
}
