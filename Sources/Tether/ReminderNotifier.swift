import AppKit
import EventKit

/// An open Apple Reminder with a due date.
struct OpenReminder: Equatable {
    let id: String
    let title: String
    let due: Date
    let hasTime: Bool
}

/// One line in “Coming up”.
struct ComingUp: Identifiable, Equatable {
    let id: String
    let title: String
    let due: Date?
    let hasTime: Bool
    /// Where Tether heard it, when it added it.
    let source: String?
    var done = false

    /// "Today, 6:00 PM · from Messages"
    func when(now: Date = Date(), calendar cal: Calendar = .current) -> String {
        var parts: [String] = []
        if let due {
            let days = cal.dateComponents([.day], from: cal.startOfDay(for: now), to: cal.startOfDay(for: due)).day ?? 0
            var d = switch days {
            case 0: "Today"
            case 1: "Tomorrow"
            case -1: "Yesterday"
            case 2...6: due.formatted(.dateTime.weekday(.wide))
            default: due.formatted(.dateTime.month(.abbreviated).day())
            }
            if hasTime { d += ", " + due.formatted(date: .omitted, time: .shortened) }
            parts.append((hasTime ? due < now : days < 0) ? "Was due " + (days == 0 || days == -1 ? d.lowercased(first: true) : d) : d)
        }
        if let source { parts.append("from " + source) }
        return parts.isEmpty ? "No date" : parts.joined(separator: " · ")
    }
}

private extension String { func lowercased(first: Bool) -> String { prefix(1).lowercased() + dropFirst() } }

/// One thing to tell you. Several reminders at the same stage share one bar.
struct ReminderNotice: Equatable {
    enum Stage: String { case soon, now, missed, again, today, evening }
    let stage: Stage
    let items: [OpenReminder]
}

/// Sends you reminders by itself: what's on today, a heads-up before something is due, when it's due, and what you
/// missed while away. Works from every open Apple Reminder, not only the ones Tether added. All clock and
/// calendar, no AI, so it can't make anything up.
@MainActor
final class ReminderNotifier: ObservableObject {
    weak var model: AppModel?

    private let store: EKEventStore
    private var timer: Timer?
    private var changes: NSObjectProtocol?

    /// Your open Apple Reminders from three days ago to a week ahead, and ones Tether added without a date.
    @Published private(set) var coming: [ComingUp] = []
    /// Ticked off here just now; still shown for a moment, so you can take it back.
    private var finished: [String: ComingUp] = [:]

    func refresh() {
        guard !AppModel.isTest else { return }
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { if !coming.isEmpty { coming = [] }; return }
        store.fetchReminders(matching: store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)) { found in
            let all = (found ?? []).compactMap { r -> (ComingUp, Date?)? in
                guard let title = r.title, !title.isEmpty, r.notes != ReminderEngine.practiceNote else { return nil }
                let parts = r.dueDateComponents, added = ReminderEngine.madeNote
                let source = r.notes.flatMap { $0.hasPrefix(added) ? $0.dropFirst(added.count).split(separator: "\n").first.map(String.init) : nil }
                return (ComingUp(id: r.calendarItemIdentifier, title: title, due: parts.flatMap { Calendar.current.date(from: $0) }, hasTime: parts?.hour != nil,
                                 source: source == "you" ? nil : source), r.notes?.hasPrefix(added) == true ? r.creationDate : nil)
            }
            Task { @MainActor [weak self] in self?.took(all) }
        }
    }

    private func took(_ all: [(ComingUp, Date?)]) {
        var list = Self.upcoming(all, now: Date())
        for f in finished.values where !list.contains(where: { $0.id == f.id }) { list.append(f) }
        if list != coming { coming = list }
    }

    nonisolated static func upcoming(_ all: [(item: ComingUp, tetherAdded: Date?)], now: Date, calendar cal: Calendar = .current) -> [ComingUp] {
        let today = cal.startOfDay(for: now), from = today.addingTimeInterval(-3 * 86400), to = today.addingTimeInterval(8 * 86400)
        return all.filter { r in r.item.due.map { $0 >= from && $0 < to } ?? r.tetherAdded.map { now.timeIntervalSince($0) < 14 * 86400 } ?? false }
            .map(\.item).sorted { ($0.due ?? .distantFuture, $0.title) < ($1.due ?? .distantFuture, $1.title) }
    }

    /// Ticks it off in Apple Reminders, or takes that back.
    func toggle(_ c: ComingUp) {
        guard let r = store.calendarItem(withIdentifier: c.id) as? EKReminder else { return refresh() }
        r.isCompleted = !c.done
        do { try store.save(r, commit: true) } catch { model?.event("Couldn't change “\(c.title)”: \(error.localizedDescription)"); return }
        var now = c; now.done.toggle()
        if let i = coming.firstIndex(where: { $0.id == c.id }) { coming[i] = now }
        finished[c.id] = now.done ? now : nil
        if now.done {
            model?.event("Done: \(c.title)")
            Task { try? await Task.sleep(for: .seconds(8)); finished[c.id] = nil; refresh() }
        }
    }

    func pretend(_ c: [ComingUp]) { coming = c }
    private var fetching = false
    private var sent: [String: Date]
    private var snoozed: [String: Date]

    nonisolated static let headsUp: TimeInterval = 15 * 60

    static var isOn: Bool {
        get { UserDefaults.standard.object(forKey: "sendReminders") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "sendReminders") }
    }

    init(store: EKEventStore) {
        self.store = store
        sent = UserDefaults.standard.dictionary(forKey: "remindersSent") as? [String: Date] ?? [:]
        snoozed = UserDefaults.standard.dictionary(forKey: "remindersSnoozed") as? [String: Date] ?? [:]
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        if changes == nil {
            changes = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        }
        refresh()
    }

    func stop() { timer?.invalidate(); timer = nil }

    private func check() {
        // Nobody's at the Mac: hold it. It shows as "was due" when you're back; your iPhone still rings on time.
        guard Self.isOn, model?.quiet != true, !fetching, ActivityMonitor.idleSeconds < 60, NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.loginwindow",
              EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return }
        fetching = true
        Task {
            defer { fetching = false }
            let open = await openReminders()
            let now = Date()
            guard let notice = Self.next(open: open, sent: Set(sent.keys), snoozed: snoozed, now: now) else { return }
            for i in notice.items {
                sent[Self.key(i, notice.stage)] = now
                if notice.stage == .again { snoozed[i.id] = nil }
            }
            if notice.stage == .today { sent[Self.dayKey(now)] = now }
            save()
            show(notice)
        }
    }

    private func openReminders() async -> [OpenReminder] {
        let cal = Calendar.current, now = Date()
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: now.addingTimeInterval(-3 * 86400),
                                                              ending: cal.startOfDay(for: now).addingTimeInterval(2 * 86400), calendars: nil)
        return await withCheckedContinuation { done in
            store.fetchReminders(matching: predicate) { found in
                done.resume(returning: (found ?? []).compactMap { r in
                    guard let parts = r.dueDateComponents, let due = cal.date(from: parts), let title = r.title, !title.isEmpty else { return nil }
                    return OpenReminder(id: r.calendarItemIdentifier, title: title, due: due, hasTime: parts.hour != nil)
                })
            }
        }
    }

    // MARK: What to say, and when

    nonisolated static func key(_ r: OpenReminder, _ stage: ReminderNotice.Stage) -> String {
        "\(r.id)|\(stage.rawValue)|\(Int(r.due.timeIntervalSince1970))"   // a new due date starts over
    }

    nonisolated static func dayKey(_ now: Date) -> String { "day|" + AppModel.dayKey(now) }

    /// The one notice to show now, most urgent first, or nil. Each reminder gets each stage once.
    nonisolated static func next(open: [OpenReminder], sent: Set<String>, snoozed: [String: Date], now: Date,
                                 calendar cal: Calendar = .current) -> ReminderNotice? {
        let hour = cal.component(.hour, from: now)
        func new(_ r: OpenReminder, _ s: ReminderNotice.Stage) -> Bool { !sent.contains(key(r, s)) }
        let sorted = open.sorted { $0.due < $1.due }
        func notice(_ stage: ReminderNotice.Stage, _ pick: (OpenReminder) -> Bool) -> ReminderNotice? {
            let items = sorted.filter(pick)
            return items.isEmpty ? nil : ReminderNotice(stage: stage, items: items)
        }
        let back = notice(.again) { r in snoozed[r.id].map { now >= $0 } ?? false }
        if let back { return back }
        let awake = { (r: OpenReminder) in snoozed[r.id] == nil }
        let timed = { (r: OpenReminder) in r.hasTime && awake(r) }
        if let n = notice(.now, { timed($0) && $0.due <= now && now.timeIntervalSince($0.due) <= 600 && new($0, .now) }) { return n }
        if let n = notice(.soon, {
            let left = $0.due.timeIntervalSince(now)
            return timed($0) && left > 120 && left <= headsUp && new($0, .soon)
        }) { return n }
        if let n = notice(.missed, {
            let late = now.timeIntervalSince($0.due)
            return timed($0) && late > 600 && late <= 86400 && new($0, .now) && new($0, .missed)
        }) { return n }
        // Once a day, the first time you're at the Mac after 7 AM.
        if hour >= 7, !sent.contains(dayKey(now)), let n = notice(.today, { r in
            guard awake(r) else { return false }
            return r.hasTime ? cal.isDate(r.due, inSameDayAs: now) && r.due > now : cal.startOfDay(for: r.due) <= cal.startOfDay(for: now)
        }) { return n }
        if hour >= 18, let n = notice(.evening, { !$0.hasTime && awake($0) && cal.isDate($0.due, inSameDayAs: now) && new($0, .evening) }) { return n }
        return nil
    }

    nonisolated static func words(for n: ReminderNotice, now: Date) -> (title: String, message: String) {
        let first = n.items[0]
        func time(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }
        let one = n.items.count == 1
        let title: String
        switch n.stage {
        case .soon: title = one ? "Coming up in \(max(1, Int((first.due.timeIntervalSince(now) / 60).rounded()))) min" : "Coming up"
        case .now: title = "Due now"
        case .missed: title = one ? "Was due at \(time(first.due))" : "While you were away"
        case .again: title = "You asked me to remind you"
        case .today: title = one ? "On your list today" : "\(n.items.count) things on your list today"
        case .evening: title = "Still open today"
        }
        let shown = n.items.prefix(3).map { r in
            n.stage == .today && r.hasTime ? "\(r.title) (\(time(r.due)))" : r.title
        }
        let more = n.items.count - shown.count
        return (title, shown.joined(separator: " · ") + (more > 0 ? " · \(more) more" : ""))
    }

    // MARK: Showing it

    private func show(_ n: ReminderNotice) {
        let text = Self.words(for: n, now: Date())
        var actions: [BubbleAction] = []
        if n.items.count == 1, let item = n.items.first {
            if let model, let help = ReminderHelp.action(for: item.title), model.control.level != .off {
                actions.append(BubbleAction(label: help.label, primary: true) { model.control.run([help.action], why: "reminder") })
            }
            actions.append(BubbleAction(label: "Done", primary: actions.isEmpty) { [weak self] in self?.complete(item) })
            actions.append(BubbleAction(label: "In 1 hour") { [weak self] in
                self?.snoozed[item.id] = Date().addingTimeInterval(3600)
                self?.save()
                self?.model?.event("Will remind you again in an hour: \(item.title)")
            })
        } else {
            actions.append(BubbleAction(label: "Open Reminders", primary: true) {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Reminders.app"))
            })
        }
        model?.event("Reminded you: \(text.message)")
        BubbleController.shared.show(Bubble(kind: .due, title: text.title, message: text.message, actions: actions, seconds: 25))
    }

    private func complete(_ item: OpenReminder) {
        guard let r = store.calendarItem(withIdentifier: item.id) as? EKReminder else {
            model?.event("Couldn't find “\(item.title)” in Reminders")
            return
        }
        r.isCompleted = true
        do {
            try store.save(r, commit: true)
            model?.event("Done: \(item.title)")
        } catch {
            model?.event("Couldn't tick off “\(item.title)”: \(error.localizedDescription)")
        }
    }

    private func save() {
        sent = sent.filter { Date().timeIntervalSince($0.value) < 7 * 86400 }
        UserDefaults.standard.set(sent, forKey: "remindersSent")
        UserDefaults.standard.set(snoozed, forKey: "remindersSnoozed")
    }
}

/// The app a reminder needs, when its first word says so. Only opens the app; it never writes or sends anything.
enum ReminderHelp {
    static func action(for title: String) -> (label: String, action: ControlAction)? {
        if let url = ReminderEngine.link(in: title) { return ("Open link", .openURL(url)) }
        let first = title.lowercased().split(separator: " ").first.map(String.init) ?? ""
        switch first {
        case "email", "e-mail": return ("Open Mail", .openApp("Mail"))
        case "text", "message": return ("Open Messages", .openApp("Messages"))
        case "call", "facetime": return ("Open FaceTime", .openApp("FaceTime"))
        default: return nil
        }
    }
}
