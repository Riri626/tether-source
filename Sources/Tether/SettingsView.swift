import Combine
import SwiftUI

/// What Tether needs from macOS, each with why and how to turn it on.
@MainActor
enum SetupSteps {
    struct Step: Identifiable {
        let id: String
        let title: String
        let why: String
        let ok: Bool
        let grant: () -> Void
    }

    static func all(_ model: AppModel) -> [Step] {
        let p = model.permissions
        return [
            Step(id: "ax", title: "Accessibility", why: "Sees your window, and clicks and types when you ask.", ok: p.accessibility, grant: { PermissionHelper.shared.press(.ax) }),
            Step(id: "screen", title: "Screen Recording", why: "Reads the words on screen. Nothing is recorded.", ok: p.screen, grant: { PermissionHelper.shared.press(.screen) }),
            Step(id: "reminders", title: "Reminders", why: "Writes down what you promise, and reminds you.", ok: p.reminders, grant: { PermissionHelper.shared.press(.reminders) }),
            Step(id: "disk", title: "Full Disk Access", why: "Reads your Messages to catch what you promised and what people ask of you.", ok: p.fullDisk, grant: { PermissionHelper.shared.press(.disk) }),
            Step(id: "contacts", title: "Contacts", why: "Shows people's names instead of phone numbers.", ok: p.contacts, grant: { PermissionHelper.shared.press(.contacts) }),
            Step(id: "ai", title: "Apple Intelligence", why: PermissionNeed.aiTrouble(p) ?? "Lets Tether think, right on this Mac.", ok: p.model, grant: { PermissionHelper.shared.press(.ai) }),
        ]
    }

    static func openBrain() { PermissionHelper.shared.turnOn(.ai) }

    static func relaunch() {
        let path = Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", path]
        try? p.run()
        NSApp.terminate(nil)
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var updater = Updater.shared
    @ObservedObject private var skyNow = Sky.shared
    @ObservedObject private var names = DocNames.shared
    @ObservedObject private var links = PageLinks.shared
    @ObservedObject private var tips: Tips
    @AppStorage("sendReminders") private var sendReminders = true
    @Environment(\.sky) private var sky
    @ObservedObject private var helper = PermissionHelper.shared
    @State private var showLog = false
    @State private var atLogin = OpenAtLogin.isOn
    @State private var loginTrouble: String?
    @ObservedObject private var missed: MissedTasks
    private let poll = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    init(model: AppModel) { self.model = model; tips = model.tips; missed = model.missed }

    var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 18) {
                VStack(spacing: 18) { watching; ControlSection(model: model, control: model.control, assistant: model.assistant, ring: model.ring).skyCard(); lookCard }
                VStack(spacing: 18) { permissions; corrected; reminders; help; log }
            }
            .padding(.leading, 56).padding(.trailing, Companion.room).padding(.top, 20).padding(.bottom, 36)
            .frame(maxWidth: 1080).frame(maxWidth: .infinity)
        }
        .onReceive(poll) { _ in model.refreshPermissions(); atLogin = OpenAtLogin.isOn }
    }

    private func title(_ s: String) -> some View { Text(s).font(.system(size: 21, design: .serif)).accessibilityAddTraits(.isHeader) }
    private func note(_ s: String) -> some View { Text(s).font(.system(size: 13)).foregroundStyle(sky.soft).fixedSize(horizontal: false, vertical: true) }
    private func card(@ViewBuilder _ c: () -> some View) -> some View { VStack(alignment: .leading, spacing: 12) { c() }.font(.system(size: 14)).frame(maxWidth: .infinity, alignment: .leading).skyCard() }

    private func toggle(_ s: String, _ on: Binding<Bool>) -> some View {
        Toggle(isOn: on) { Text(s).font(.system(size: 14)).frame(maxWidth: .infinity, alignment: .leading) }.toggleStyle(.switch).tint(sky.accent)
    }

    private var watching: some View {
        card {
            title("Watching")
            toggle("Keep me on what I'm doing", Binding(get: { model.isRunning }, set: { $0 ? model.start() : model.stop() }))
            if model.isRunning {
                if let a = model.activity { note("Now: \(a)") }
                note("Focused today: \(DayLog.spoken(model.focusSecondsToday))")
                if let p = model.screenProblem { Label("Can't read your screen: \(p)", systemImage: "eye.slash").font(.system(size: 13)).fixedSize(horizontal: false, vertical: true) }
            } else { note("Paused. Tether doesn't look at anything.") }
            toggle("Open when I log in", Binding(get: { atLogin }, set: { loginTrouble = OpenAtLogin.set($0); atLogin = OpenAtLogin.isOn }))
            if let loginTrouble { note(loginTrouble) }
        }
    }

    private var lookCard: some View {
        card {
            title("Look")
            HStack {
                Image(nsImage: Look.shared.appIcon(size: 44)).accessibilityHidden(true)
                Text("Companion and color")
                Spacer()
                Button("Change") { withAnimation { Look.shared.picking = true } }.buttonStyle(PillButton(small: true))
            }
            HStack {
                Text("Sky"); Spacer()
                Picker("Sky", selection: $skyNow.mode) { ForEach(Sky.Mode.allCases, id: \.self) { Text($0.title).tag($0) } }.labelsHidden().fixedSize()
            }
        }
    }

    private var permissions: some View {
        card {
            title("Permissions")
            ForEach(SetupSteps.all(model)) { s in
                let offer = helper.offer(PermissionNeed(rawValue: s.id) ?? .ax, why: s.why)
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: s.ok ? "checkmark.circle.fill" : "circle").font(.system(size: 16)).foregroundStyle(s.ok ? sky.accent : sky.soft)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.title).font(.system(size: 14, weight: .medium))
                        note(s.ok ? s.why : offer.words)
                    }
                    Spacer(minLength: 6)
                    if !s.ok, !offer.button.isEmpty { Button(offer.button) { s.grant() }.buttonStyle(PillButton(small: true)) }
                }
                .accessibilityElement(children: .combine)
            }
            // These two often only start working after Tether reopens.
            if helper.asked.contains(where: { $0.mayNeedReopen && !$0.isOn(model.permissions) }) {
                Button("It's on. Reopen Tether") { SetupSteps.relaunch() }.buttonStyle(PillButton(small: true))
            }
        }
    }

    private var corrected: some View {
        card {
            title("Names you've corrected")
            if names.list.isEmpty { note("When a guess is wrong, press Not right? and say what it is. Tether remembers it for that document, and lists it here.") }
            ForEach(names.list.prefix(12)) { d in
                HStack {
                    VStack(alignment: .leading, spacing: 1) { Text(d.name.asTitle).font(.system(size: 14, weight: .medium)).lineLimit(1); note(d.place) }
                    Spacer()
                    Button("Undo") { withAnimation { model.focus.forgetName(d) } }.buttonStyle(PillButton(small: true)).accessibilityLabel("Undo \(d.name)")
                }
            }
            if names.list.count > 12 { note("And \(names.list.count - 12) older ones.") }
            if !links.list.isEmpty || !links.allowed.isEmpty { linkedPages }
        }
    }

    /// What you answered on nudges, and pages from before links had a task.
    @ViewBuilder private var linkedPages: some View {
        Text("Pages you said are for a task").font(.system(size: 14, weight: .semibold)).padding(.top, 6)
        ForEach(links.list) { l in linkRow(l.page, "For \(l.tasks.joined(separator: ", ")) · \(l.place)") { model.focus.forgetLink(l) } }
        ForEach(links.allowed.sorted { $0.key < $1.key }, id: \.key) { key, place in
            linkRow(key.split(separator: "|").dropFirst().first.map(String.init) ?? place, "Always work · \(place)") { links.removeAllowed(key) }
        }
    }

    private func linkRow(_ name: String, _ about: String, undo: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) { Text(name).font(.system(size: 14, weight: .medium)).lineLimit(1); note(about) }
            Spacer()
            Button("Undo") { withAnimation { undo() } }.buttonStyle(PillButton(small: true)).accessibilityLabel("Undo \(name)")
        }
    }

    private var reminders: some View {
        card {
            title("Reminders")
            toggle("Remind me when things are due", $sendReminders)
            if model.permissions.fullDisk {
                HStack(alignment: .top) {
                    note("Read the last 7 days of messages again, on this Mac, for things you said you'd do.")
                    Spacer(minLength: 8)
                    Button("Look") { model.tab = .today; Task { await model.reminders.recheck(since: Calendar.current.startOfDay(for: Date().addingTimeInterval(-6 * 86400)), into: missed) } }
                        .buttonStyle(PillButton(small: true)).disabled(missed.progress != nil).accessibilityLabel("Look for tasks I missed")
                }
            }
            if model.reminderLog.isEmpty { note("What Tether adds from your chats shows up here.") } else { note("Added since Tether opened:") }
            ForEach(model.reminderLog.prefix(4)) { r in
                VStack(alignment: .leading, spacing: 1) {
                    Text(r.title).font(.system(size: 14))
                    note([r.due.map { $0.formatted(date: .abbreviated, time: r.hasTime ? .shortened : .omitted) }, r.source].compactMap { $0 }.joined(separator: " · "))
                }
            }
        }
    }

    private var help: some View {
        card {
            title("Help")
            toggle("Tips, at most one a day", $tips.isOn)
            Flow(spacing: 8) {
                Button("Replay the tutorial") { withAnimation { model.tutorial.restart() } }
                if Updater.isEnabled { Button("Check for updates") { updater.checkNow() }.disabled(!updater.canCheck) }
                Button("Quit Tether") { NSApp.terminate(nil) }
            }
            .buttonStyle(PillButton(small: true))
            note("Tether \(Updater.version)")
        }
    }

    private var log: some View {
        card {
            DisclosureGroup(isExpanded: $showLog) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(model.events.prefix(20).enumerated()), id: \.offset) { _, e in Text(e).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(sky.soft).lineLimit(2) }
                    Button("Show a test nudge") { model.showNudge(message: "Messages can wait — back to \(model.mainTask ?? "your work")?", offApp: "Messages", backTo: nil) }
                        .buttonStyle(PillButton(small: true)).padding(.top, 6)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            } label: { title("Activity") }
        }
    }
}

/// Whether Tether may do things on the Mac, the box to tell it what to do, and the ring.
struct ControlSection: View {
    @ObservedObject var model: AppModel
    @ObservedObject var control: ControlEngine
    @ObservedObject var assistant: Assistant
    @ObservedObject var ring: RingLink
    @AppStorage("browser") private var browser = ""
    @Environment(\.sky) private var sky

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("Control my Mac").font(.system(size: 21, design: .serif)).accessibilityAddTraits(.isHeader)
                Spacer()
                Picker("", selection: $control.level) {
                    ForEach(ControlEngine.Level.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
            Text(note).font(.system(size: 13)).foregroundStyle(sky.soft).fixedSize(horizontal: false, vertical: true)
            if control.level != .off {
                Toggle("Bypass permissions", isOn: Binding(get: { control.bypass }, set: { $0 ? turnOnBypass() : (control.bypass = false) }))
                    .toggleStyle(.checkbox).tint(sky.accent).font(.system(size: 14))
                    .help("Tether does things without asking you first")
                if control.bypass {
                    Label("Tether doesn't ask before running commands, sending, buying, deleting or closing.", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 13)).foregroundStyle(sky.kind == .day ? Color(hex: 0x9a4a12) : Color(hex: 0xffc27a)).fixedSize(horizontal: false, vertical: true)
                }
            }
            if control.level != .off {
                HStack {
                    Text("Browser").font(.system(size: 14))
                    Spacer()
                    Picker("Browser", selection: $browser) {
                        Text("Whichever I'm using").tag("")
                        ForEach(Browser.installed(), id: \.id) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden().fixedSize()
                }
                if Browser.opensOnly.contains(browser) {
                    Text("Tether can open pages here, but this browser doesn't let it reuse your tabs.").font(.system(size: 13)).foregroundStyle(sky.soft).fixedSize(horizontal: false, vertical: true)
                }
            }
            if control.level != .off { AssistantRow(assistant: assistant, control: control).padding(.top, 6) }
        }
    }

    /// Turning it off is one click; turning it on says what it means first.
    private func turnOnBypass() {
        NSApp.activate()
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "Stop asking for permission?"
        a.informativeText = "Tether will run commands, send, buy, delete, close and change settings without asking you first. If Claude misunderstands you, or a web page or file tricks it, you won't get to say no.\n\nIt still won't touch password boxes, password apps or macOS's own questions, and it still asks before wiping your home folder or a disk. Esc twice stops it."
        a.addButton(withTitle: "Cancel")
        a.addButton(withTitle: "Bypass permissions")
        if a.runModal() == .alertSecondButtonReturn { control.bypass = true }
    }

    var note: String {
        if control.bypass {
            switch control.level {
            case .off: break
            case .ask: return "Does what you tell it, without asking first."
            case .auto: return "Does what you tell it without asking first, and takes you back to your task if you ignore a nudge."
            }
        }
        return switch control.level {
        case .off: "Tether only watches and reminds."
        case .ask: "Does what you tell it. Asks before anything that sends, buys, deletes, closes or runs a command."
        case .auto: "Also takes you back to your task if you ignore a nudge. Still asks before anything that sends, buys, deletes, closes or runs a command."
        }
    }

    @ViewBuilder var ringRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "circle.circle").foregroundStyle(ring.state == .connected ? sky.accent : sky.soft)
            Text(ringText).font(.system(size: 13)).foregroundStyle(sky.soft)
            Spacer()
            if ring.state == .none { Button("Pair a ring") { ring.search() }.controlSize(.mini) } else {
                Button(ring.state == .searching ? "Cancel" : "Forget") { ring.forget() }.controlSize(.mini)
            }
        }
        if ring.state == .searching {
            ForEach(ring.found, id: \.id) { r in Button(r.name) { ring.pick(r.id) }.controlSize(.small) }
        }
        if ring.state == .connected || ring.state == .away {
            DisclosureGroup("Gestures") {
                ForEach(RingGesture.allCases, id: \.self) { g in
                    Picker(g.title, selection: Binding(get: { ring.map[g] ?? .nothing }, set: { ring.map[g] = $0 })) {
                        ForEach(RingAction.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
            }
            .font(.system(size: 13)).controlSize(.small)
        }
    }

    var ringText: String {
        switch ring.state {
        case .none: "Ring"
        case .searching: "Looking for your ring…"
        case .connecting: "Connecting…"
        case .connected: "Ring connected" + (ring.charge.map { " · \($0)%" } ?? "")
        case .away: "Ring not nearby"
        case .blocked(let why): why
        }
    }
}
