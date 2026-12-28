import EventKit
import SwiftUI

/// Something you said you'd do that Tether never wrote down, or that someone asked of you. Only a suggestion: nothing goes in Reminders until you add it.
struct MissedTask: Codable, Identifiable, Equatable {
    let id: Int64
    let title: String
    let due: DateComponents?
    let source: String
    let said: Date
    /// Someone else asked for it. You never said you would.
    var asked: Bool?

    /// "Was due Friday, 5:00 PM · from Messages · Maya"
    var when: String {
        let line = ComingUp(id: "", title: title, due: due.flatMap { Calendar.current.date(from: $0) }, hasTime: due?.hour != nil, source: source).when()
        return "\(asked == true ? "Asked" : "Said") \(said.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())) · " + line
    }
}

/// What Tether suggests from your messages: work people ask of you, as it comes in, and what looking back finds.
@MainActor
final class MissedTasks: ObservableObject {
    @Published private(set) var list: [MissedTask] = []
    /// How many are checked, of how many; nil when it isn't looking.
    @Published private(set) var progress: (done: Int, of: Int)?
    /// Looked, and there was nothing.
    @Published private(set) var nothing = false

    /// Titles you said no to. They don't come back.
    private(set) var turnedDown: [String]
    nonisolated static let most = 8, days = 7.0

    private let store: UserDefaults?
    init(store: UserDefaults? = AppModel.isTest ? nil : .standard) {
        self.store = store
        turnedDown = store?.stringArray(forKey: "suggestionsTurnedDown") ?? []
        list = store?.data(forKey: "missedTasks").flatMap { try? JSONDecoder().decode([MissedTask].self, from: $0) } ?? []
        tidy()
    }

    var shows: Bool { progress != nil || nothing || !list.isEmpty }

    func began() { progress = (0, 0); nothing = false }
    func step(_ done: Int, of all: Int) { progress = (done, all) }
    func found(_ t: MissedTask) { list.append(t); save() }
    func ended() { progress = nil; nothing = list.isEmpty; list.sort { $0.said > $1.said }; save() }
    /// It's in Reminders now.
    func remove(_ t: MissedTask) { list.removeAll { $0.id == t.id }; save() }
    func dismiss(_ t: MissedTask) { turnDown([t]); remove(t) }
    func close() { nothing = false; turnDown(list); list = []; save() }

    /// Already on the list, or you said no to it.
    func knows(_ title: String) -> Bool { ReminderEngine.overlaps(title, list.map(\.title) + turnedDown) }

    /// Someone asked for something. Newest first, and only a handful: old ones make room.
    func suggest(_ t: MissedTask) {
        guard !list.contains(where: { $0.id == t.id }), !knows(t.title) else { return }
        list.append(t); list.sort { $0.said > $1.said }
        tidy(); save()
    }

    /// You promised it yourself, so it's a reminder already.
    func wrote(_ title: String) { list.removeAll { ReminderEngine.overlaps(title, [$0.title]) }; save() }

    /// Things asked of you go after a week, or when there are too many.
    func tidy(now: Date = Date()) {
        var n = 0
        list = list.filter { t in
            guard t.asked == true else { return true }
            n += 1
            return n <= Self.most && now.timeIntervalSince(t.said) < Self.days * 86400
        }
    }

    private func turnDown(_ l: [MissedTask]) { turnedDown = Array((turnedDown + l.map(\.title)).suffix(100)); store?.set(turnedDown, forKey: "suggestionsTurnedDown") }
    func pretend(_ l: [MissedTask]) { list = l }

    private func save() { store?.set(try? JSONEncoder().encode(list), forKey: "missedTasks") }
}

/// On Today, only while there's something in it.
struct MissedCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var missed: MissedTasks
    @Environment(\.sky) private var sky

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(missed.list.contains { $0.asked == true } ? "Want to do these?" : "Did you mean to do these?").font(.system(size: 22, design: .serif)).accessibilityAddTraits(.isHeader)
                Spacer()
                if missed.progress == nil { Button("Close") { withAnimation { missed.close() } }.buttonStyle(PillButton(small: true)) }
            }
            if let p = missed.progress {
                Text(p.of == 0 ? "Looking through your messages…" : "Checking \(min(p.done + 1, p.of)) of \(p.of)…").font(.system(size: 14)).foregroundStyle(sky.soft)
            } else if missed.nothing {
                Text("Nothing missed.").font(.system(size: 14)).foregroundStyle(sky.soft)
            } else {
                Text("From your messages. Nothing is added until you say so.").font(.system(size: 14)).foregroundStyle(sky.soft).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(missed.list) { t in
                HStack(alignment: .top, spacing: 11) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.title).font(.system(size: 15, weight: .medium)).lineLimit(2)
                        Text(t.when).font(.system(size: 13)).foregroundStyle(sky.soft).lineLimit(2)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Add") { if model.reminders.add(title: t.title, due: t.due, source: t.source) { withAnimation { missed.remove(t) } } }
                        .buttonStyle(PillButton(small: true)).accessibilityLabel("Add \(t.title)")
                    Button { withAnimation { missed.dismiss(t) } } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(sky.soft).frame(width: 26, height: 26).contentShape(Rectangle()) }
                        .buttonStyle(.plain).help("Not a task").accessibilityLabel("Not a task: \(t.title)")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).skyCard()
    }
}
