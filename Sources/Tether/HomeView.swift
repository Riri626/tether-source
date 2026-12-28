import SwiftUI

enum HomeTab: String, CaseIterable { case today = "Today", map = "Map", settings = "Settings" }

/// The app's window: today, the map and the settings under one sky. New people see the tutorial here first.
struct HomeView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var tutorial: Tutorial
    @ObservedObject private var look = Look.shared
    @ObservedObject private var sky = Sky.shared

    init(model: AppModel) { self.model = model; tutorial = model.tutorial }

    var body: some View {
        let c = sky.colors
        ZStack {
            SkyBackground()
            if tutorial.isOn {
                GeometryReader { g in TutorialView(model: model, under: Companion.top(g.size.height) + Companion.big) }
            } else if look.picking {
                LookView(look: look, bare: true) { look.seenPicker = true; withAnimation { look.picking = false } }.frame(maxWidth: 1000)
            } else {
                VStack(spacing: 0) {
                    HomeTabs(tab: $model.tab).padding(.top, 14).padding(.bottom, 6)
                    UpdateRow().frame(width: 300).padding(.vertical, 4)
                    switch model.tab {
                    case .today: TodayView(model: model)
                    case .map: MapView(memory: model.memory)
                    case .settings: SettingsView(model: model)
                    }
                }
            }
            // Over the tutorial and the tabs: one companion that moves from one to the other.
            if tutorial.isOn || !look.picking { GeometryReader { g in CompanionView(model: model, height: g.size.height) } }
        }
        .frame(minWidth: 940, minHeight: 640)
        .under(c)
        .animation(.easeInOut(duration: 0.8), value: sky.isNight)   // not on every colour: the wheel must keep up with your hand
        .onAppear { if !AppModel.isTest { NSApp.activate() }; model.refreshPermissions(); model.notifier.refresh(); if !tutorial.isOn { model.companion.greet() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refreshPermissions(); model.notifier.refresh() }
    }
}

struct HomeTabs: View {
    @Binding var tab: HomeTab
    @Environment(\.sky) private var sky
    var body: some View {
        HStack(spacing: 4) {
            ForEach(HomeTab.allCases, id: \.self) { t in
                Button { withAnimation(.snappy(duration: 0.2)) { tab = t } } label: {
                    Text(t.rawValue).font(.system(size: 13.5, weight: tab == t ? .semibold : .medium)).foregroundStyle(tab == t ? sky.ink : sky.soft)
                        .padding(.horizontal, 17).frame(height: 30).background(tab == t ? sky.pill : .clear, in: Capsule(style: .circular)).contentShape(Capsule(style: .circular))
                }
                .buttonStyle(.plain).accessibilityAddTraits(tab == t ? .isSelected : [])
            }
        }
    }
}

// MARK: - Today

/// What “Working on” says right now, also when there's nothing to say yet.
struct TaskLine: Equatable {
    /// `wait`: nothing to press.
    enum Fix: Equatable { case none, notRight, endBreak, start, permission(String), wait }
    var small: String
    var big: String
    var note: String?
    var fix: Fix

    @MainActor init(_ m: AppModel, now: Date = Date()) {
        self = Self.of(running: m.isRunning, breakUntil: m.breakUntil, task: m.mainTask, permissions: m.permissions, problem: m.screenProblem, now: now, claude: m.assistant.isOn)
    }

    init(small: String, big: String, note: String? = nil, fix: Fix) { self.small = small; self.big = big; self.note = note; self.fix = fix }

    static func of(running: Bool, breakUntil: Date?, task: String?, permissions p: AppModel.Permissions, problem: String?, now: Date, claude: Bool = false) -> TaskLine {
        if !running { return .init(small: "Paused", big: "Tether isn't watching.", fix: .start) }
        if let b = breakUntil, b > now { return .init(small: "On a break", big: "Back at \(b.formatted(date: .omitted, time: .shortened))", note: "No nudges until then.", fix: .endBreak) }
        if p.cantThink, p.accessibility { return .init(small: "On this Mac", big: "Just ask.", note: "This Mac can't run Apple Intelligence, so Tether can't tell what you're working on. It can still do things when you ask.", fix: .wait) }
        if !p.model, p.missing == .downloading { return .init(small: "Almost ready", big: "Your Mac is still downloading its AI.", note: "Tether starts by itself when it's done.", fix: .wait) }
        if !p.model, p.missing == .off { return .init(small: "Before it can help", big: "Turn on Apple Intelligence.", note: "Tether thinks with the AI that's built into your Mac. \(p.modelStatus)", fix: .permission("ai")) }
        if !p.accessibility { return .init(small: "Before it can help", big: "Turn on Accessibility.", note: p.cantThink ? "It lets Tether click and type when you ask." : "Without it, Tether can't tell which window you're in.", fix: .permission("ax")) }
        if !p.screen { return .init(small: "Before it can help", big: "Let Tether see your work.", note: "Turn on Screen Recording. Nothing is recorded, and what it reads stays on this Mac\(claude ? ", unless you ask Claude about it" : "").", fix: .permission("screen")) }
        guard let task else { return .init(small: "Working on", big: "Nothing yet.", note: "Start on something, and its name shows up here.", fix: .none) }
        return .init(small: "Working on", big: task.asTitle, note: problem.map { "Tether can't read this window: \($0)" }, fix: .notRight)
    }
}

struct TodayView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var day: DayBook
    @ObservedObject private var notifier: ReminderNotifier
    @ObservedObject private var control: ControlEngine
    @ObservedObject private var missed: MissedTasks
    @Environment(\.sky) private var sky
    @State private var fixing = false
    @State private var ask = ""
    @FocusState private var typing: Bool
    /// In full screen the page stays together in the middle.
    static let widest: CGFloat = 1240

    init(model: AppModel, fixing: Bool = false) {
        self.model = model; day = model.day; notifier = model.notifier; control = model.control; missed = model.missed; _fixing = State(initialValue: fixing)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    header
                    HStack(alignment: .top, spacing: 20) {
                        dayCard.containerRelativeFrame(.horizontal) { w, _ in max(300, (min(w, Self.widest) - 96 - 20) * 0.574) }
                        VStack(spacing: 20) {
                            if missed.shows { MissedCard(model: model, missed: missed) }
                            comingCard
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, 48).padding(.top, 34).padding(.bottom, control.level == .off ? Companion.room : 24)
                .frame(maxWidth: Self.widest).frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            if control.level != .off { askRow.padding(.leading, 48).padding(.trailing, Companion.room).padding(.bottom, 28).frame(maxWidth: Self.widest) }
        }
        .animation(.snappy, value: fixing)
    }

    @ViewBuilder private var header: some View {
        let line = TaskLine(model)
        VStack(alignment: .leading, spacing: 6) {
            Text(line.small).font(.system(size: 16, weight: .medium)).foregroundStyle(sky.soft)
            Text(line.big).font(.system(size: line.big.count > 34 ? 44 : 60, design: .serif)).lineSpacing(-6).lineLimit(2).minimumScaleFactor(0.7)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            if let n = line.note { Text(n).font(.system(size: 15)).foregroundStyle(sky.soft).padding(.top, 2) }
            Group {
                if fixing, [.notRight, .none].contains(line.fix) {
                    NotRightView(model: model) { fixing = false }.frame(width: 520, alignment: .leading)
                } else {
                    HStack(spacing: 10) {
                        switch line.fix {
                        case .notRight:
                            Button("Not right?") { fixing = true }.buttonStyle(PillButton())
                            Button("Take a break") { model.takeBreak() }.buttonStyle(PillButton())
                        case .none: Button("Tell Tether what you're doing") { fixing = true }.buttonStyle(PillButton())
                        case .endBreak: Button("End the break") { model.endBreak() }.buttonStyle(PillButton())
                        case .start: Button("Start watching") { model.start() }.buttonStyle(PillButton(main: true))
                        case .wait: EmptyView()
                        case .permission(let id): Button("Turn it on") { SetupSteps.all(model).first { $0.id == id }?.grant() }.buttonStyle(PillButton(main: true))
                            if id == "screen" { Button("I turned it on. Reopen Tether") { SetupSteps.relaunch() }.buttonStyle(PillButton()) }
                        }
                    }
                }
            }
            .padding(.top, 12)
        }
    }

    private var dayCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Your day").font(.system(size: 22, design: .serif)).accessibilityAddTraits(.isHeader)
            TimelineView(.everyMinute) { t in DayLanes(log: day.log, now: t.date) }
        }
        .frame(maxWidth: .infinity, alignment: .leading).skyCard()
    }

    private var comingCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Coming up").font(.system(size: 22, design: .serif)).accessibilityAddTraits(.isHeader)
            if !model.permissions.reminders {
                Text("Tether can keep what you promise in Apple Reminders.").font(.system(size: 14)).foregroundStyle(sky.soft)
                Button("Turn on Reminders") { model.requestReminders() }.buttonStyle(PillButton(small: true))
            } else if notifier.coming.isEmpty {
                Text("Nothing to remember. When you promise something in a chat, it shows up here.").font(.system(size: 14)).foregroundStyle(sky.soft).fixedSize(horizontal: false, vertical: true)
            } else { ComingList(notifier: notifier, most: 6) }
        }
        .frame(maxWidth: .infinity, alignment: .leading).skyCard()
    }

    private var askRow: some View {
        HStack(spacing: 14) {
            Button { control.talk() } label: { Image(systemName: "waveform").font(.system(size: 18, weight: .semibold)).foregroundStyle(sky.accent).frame(width: 30, height: 30).contentShape(Rectangle()) }
                .buttonStyle(.plain).help("Talk to Tether").accessibilityLabel("Talk to Tether")
            TextField("", text: $ask, prompt: Text("Ask or tell Tether anything").foregroundStyle(sky.soft)).textFieldStyle(.plain).font(.system(size: 16)).focused($typing)
                .accessibilityLabel("Ask or tell Tether anything")
                .onSubmit { let t = ask.trimmingCharacters(in: .whitespaces); ask = ""; typing = false; if !t.isEmpty { control.ask(t) } }
            KeyCaps()
        }
        .padding(.horizontal, 18).frame(height: 56).background(sky.pill, in: Capsule(style: .circular)).overlay(Capsule(style: .circular).strokeBorder(sky.pillEdge))
    }
}

/// A line for each thing you did today, with a bar where you did it.
struct DayLanes: View {
    let log: DayLog
    let now: Date
    @Environment(\.sky) private var sky

    var body: some View {
        let lanes = log.lanes()
        if let span = log.span(now: now), !lanes.isEmpty {
            let whole = span.end.timeIntervalSince(span.start)
            VStack(spacing: 13) {
                ForEach(Array(lanes.enumerated()), id: \.element.id) { i, lane in
                    HStack(spacing: 12) {
                        Text(lane.name.asTitle).font(.system(size: 14, weight: .medium)).lineLimit(1).frame(width: 138, alignment: .leading).help(lane.name.asTitle)
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule(style: .circular).fill(sky.ink.opacity(0.07))
                                ForEach(Array(lane.blocks.enumerated()), id: \.offset) { _, b in
                                    let w = max(4, g.size.width * b.seconds / whole)
                                    RoundedRectangle(cornerRadius: min(w, 14) / 2, style: .continuous).fill(sky.lane(i, rest: lane.rest)).frame(width: w)
                                        .offset(x: min(g.size.width - w, g.size.width * b.start.timeIntervalSince(span.start) / whole))
                                }
                            }
                        }
                        .frame(height: 14)
                        Text(DayLog.spoken(lane.seconds)).font(.system(size: 13)).monospacedDigit().foregroundStyle(sky.soft).frame(width: 74, alignment: .trailing)
                    }
                    .accessibilityElement().accessibilityLabel("\(lane.name.asTitle), \(DayLog.spoken(lane.seconds))")
                }
                HStack(spacing: 12) {
                    Color.clear.frame(width: 138)
                    GeometryReader { g in
                        ForEach(log.hours(now: now), id: \.self) { h in
                            let x = g.size.width * h.timeIntervalSince(span.start) / whole
                            // The last one would run into the numbers.
                            if x < g.size.width - 30 { Text(h.formatted(.dateTime.hour())).font(.system(size: 11.5)).foregroundStyle(sky.soft).fixedSize().offset(x: x) }
                        }
                    }
                    Color.clear.frame(width: 74)
                }
                .frame(height: 15).accessibilityHidden(true)
            }
        } else {
            Text("Your day fills in as you work.").font(.system(size: 14)).foregroundStyle(sky.soft)
        }
    }
}

struct ComingList: View {
    @ObservedObject var notifier: ReminderNotifier
    var most = 3
    var compact = false
    @Environment(\.sky) private var sky

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 14) {
            ForEach(notifier.coming.prefix(most)) { r in
                HStack(alignment: .top, spacing: 11) {
                    Button { withAnimation(.snappy) { notifier.toggle(r) } } label: {
                        Image(systemName: r.done ? "checkmark.circle.fill" : "circle").font(.system(size: compact ? 15 : 19)).foregroundStyle(r.done ? sky.accent : sky.soft).contentShape(Circle())
                    }
                    .buttonStyle(.plain).help(r.done ? "Not done after all" : "Done").accessibilityLabel((r.done ? "Done: " : "Tick off: ") + r.title)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.title).font(.system(size: compact ? 13 : 15, weight: .medium)).strikethrough(r.done).lineLimit(2)
                        Text(r.done ? "Done" : r.when()).font(.system(size: compact ? 11.5 : 13)).foregroundStyle(sky.soft).lineLimit(1)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
            let more = notifier.coming.dropFirst(most).filter { !$0.done }.count
            if more > 0 { Text("\(more) more in Reminders").font(.system(size: compact ? 11.5 : 13)).foregroundStyle(sky.soft) }
        }
    }
}

// MARK: - Not right?

/// Fixes a wrong guess where you see it: in the window, the menu and the bar.
struct NotRightView: View {
    @ObservedObject var model: AppModel
    let onDone: () -> Void
    @Environment(\.sky) private var sky
    @State private var choices: [String]
    @State private var typing = false
    @State private var typed = ""
    @State private var thanks: String?
    @FocusState private var focused: Bool

    init(model: AppModel, thanks: String? = nil, onDone: @escaping () -> Void) {
        self.model = model; self.onDone = onDone
        _choices = State(initialValue: model.wrongGuessChoices); _thanks = State(initialValue: thanks)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let thanks {
                Label(thanks, systemImage: "checkmark.circle.fill").font(.system(size: 14, weight: .medium)).fixedSize(horizontal: false, vertical: true)
            } else {
                HStack {
                    Text("What are you doing?").font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Button { onDone() } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(sky.soft).frame(width: 22, height: 22).contentShape(Rectangle()) }
                        .buttonStyle(.plain).accessibilityLabel("Never mind")
                }
                if typing {
                    HStack(spacing: 8) {
                        TextField("", text: $typed, prompt: Text("Type its name").foregroundStyle(sky.soft)).textFieldStyle(.plain).font(.system(size: 14)).focused($focused).onSubmit(save)
                            .padding(.horizontal, 14).frame(height: 34).background(sky.pill, in: Capsule(style: .circular)).overlay(Capsule(style: .circular).strokeBorder(sky.pillEdge)).accessibilityLabel("What are you doing?")
                        Button("Save", action: save).buttonStyle(PillButton(main: true, small: true)).disabled(NotRight.tidy(typed) == nil)
                    }
                    .onAppear { focused = true }
                } else {
                    Flow(spacing: 7) {
                        ForEach(choices, id: \.self) { c in Button { pick(c) } label: { Text(c.asTitle).lineLimit(1).truncationMode(.tail).frame(maxWidth: 220) }.buttonStyle(PillButton(small: true)) }
                        Button("Something else…") { typing = true }.buttonStyle(PillButton(small: true))
                        Button("Nothing, I'm on a break") { model.takeBreak(); onDone() }.buttonStyle(PillButton(small: true))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).skyCard(14)
    }

    private func save() { if let t = NotRight.tidy(typed) { pick(t) } }

    private func pick(_ name: String) {
        withAnimation(.snappy) { thanks = model.correct(to: name) }
        Task { try? await Task.sleep(for: .seconds(2.6)); onDone() }
    }
}

/// Puts things next to each other and goes on below when a line is full.
struct Flow: Layout {
    var spacing: CGFloat = 8
    /// Each line in the middle.
    var centered = false

    private func place(_ width: CGFloat, _ subviews: Subviews) -> (spots: [CGRect], size: CGSize) {
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0, out: [CGRect] = []
        for s in subviews {
            var size = s.sizeThatFits(.unspecified)
            size.width = min(size.width, width)
            if x > 0, x + size.width > width { x = 0; y += line + spacing; line = 0 }
            out.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing; line = max(line, size.height); widest = max(widest, x - spacing)
        }
        if centered {
            for top in Set(out.map(\.minY)) {
                let its = out.indices.filter { out[$0].minY == top }, end = its.map { out[$0].maxX }.max() ?? 0
                for i in its { out[i].origin.x += (widest - end) / 2 }
            }
        }
        return (out, CGSize(width: widest, height: y + line))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { place(proposal.width ?? .infinity, subviews).size }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (s, r) in zip(subviews, place(bounds.width, subviews).spots) { s.place(at: CGPoint(x: bounds.minX + r.minX, y: bounds.minY + r.minY), proposal: .init(r.size)) }
    }
}

// MARK: - The menu

/// A small card under the menu bar icon: what you're on, what's next, and three ways on.
struct MenuView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var notifier: ReminderNotifier
    @ObservedObject private var control: ControlEngine
    @ObservedObject private var skyNow = Sky.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @State private var fixing = false

    init(model: AppModel) { self.model = model; notifier = model.notifier; control = model.control }

    var body: some View {
        let sky = skyNow.colors, line = TaskLine(model)
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(line.small).font(.system(size: 13)).foregroundStyle(sky.soft)
                Text(line.big).font(.system(size: 27, design: .serif)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                if let s = model.status, line.fix == .notRight || line.fix == .none { Text(s).font(.system(size: 12)).foregroundStyle(sky.soft) }
                Group {
                    switch line.fix {
                    case .notRight, .none:
                        if fixing { NotRightView(model: model) { fixing = false } } else { Button(line.fix == .none ? "Tell Tether what you're doing" : "Not right?") { fixing = true }.buttonStyle(PillButton(small: true)) }
                    case .endBreak: Button("End the break") { model.endBreak() }.buttonStyle(PillButton(small: true))
                    case .start, .wait: EmptyView()
                    case .permission(let id): Button("Turn it on") { SetupSteps.all(model).first { $0.id == id }?.grant() }.buttonStyle(PillButton(small: true))
                    }
                }
                .padding(.top, 6)
            }
            if let next = notifier.coming.first(where: { !$0.done }) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Next").font(.system(size: 13)).foregroundStyle(sky.soft)
                    Text(next.title).font(.system(size: 15, weight: .medium)).lineLimit(2)
                    if next.due != nil { Text(next.when()).font(.system(size: 13)).foregroundStyle(sky.soft) }
                }
            }
            UpdateRow { dismiss() }
            HStack(spacing: 8) {
                if control.level != .off {
                    Button { dismiss(); control.openBar() } label: { Text("Talk").frame(maxWidth: .infinity) }.buttonStyle(PillButton(main: true)).help(HotKey.words)
                }
                Button { open() } label: { Text("Open Tether").frame(maxWidth: .infinity) }.buttonStyle(PillButton())
            }
            HStack {
                Button(model.isRunning ? "Pause" : "Start watching") { model.isRunning ? model.stop() : model.start() }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.plain).font(.system(size: 13, weight: .medium)).foregroundStyle(sky.soft)
        }
        .padding(18).frame(width: 312)
        .background(SkyBackground())
        .under(sky)
        .onAppear { fixing = false; model.refreshPermissions(); notifier.refresh() }
    }

    private func open() { dismiss(); openWindow(id: "home"); AppDelegate.openHome?() }
}
