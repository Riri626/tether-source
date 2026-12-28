import AppKit
import AVFoundation
import Combine
import SwiftUI

/// Up to six small screens for new people, and again from Settings. You pick a colour and a companion, and it shows you around:
/// one thing to do on each screen, and a permission only where it's needed.
@MainActor
final class Tutorial: ObservableObject {
    enum Step: Int, CaseIterable { case color, pick, see, nudge, promise, ask, done }
    /// A switch the See screen asks for, one at a time. The raw value is its id in `SetupSteps`.
    enum Card: String { case ax, screen, ai }
    /// The pretend nudge at the top of the screen.
    enum Practice { case ready, showing, missed, answered }
    /// `refused`: no access to Reminders. `failed`: access, but it didn't save.
    enum Promise { case asked, sent, added, refused, failed }

    /// Where you are, and what has happened on this screen.
    struct Now: Equatable {
        var step = Step.color
        /// The switch whose list was opened, and whether it's still off a while later.
        var asked: Card?
        var stuck = false
        var practice = Practice.ready
        var typing = false, micOff = false, opened = false
        var promise = Promise.asked
        var diskAsked = false
    }

    /// What the companion says.
    struct Words: Equatable {
        var big: String
        var small: String
        var more: String?
        var spoken: String { [big, small, more].compactMap { $0 }.joined(separator: " ") }
    }

    /// The practice reminder in Apple Reminders. Tests use a made-up list.
    struct List {
        var ready: () -> Bool
        var ask: () async -> Void
        var add: () -> String?
        var remove: (String) -> Bool
    }

    weak var model: AppModel?
    var list: List?
    @Published private(set) var isOn: Bool
    @Published private(set) var now = Now()
    /// The tutorial is on the screen right now.
    private(set) var visible = false { didSet { model?.quiet = visible } }
    /// The See screen was needed, so it counts in the progress bar.
    private var needsSee = true

    private let store: UserDefaults?
    private var watch: NSObjectProtocol?
    private var askedAt: Date?

    init(store: UserDefaults?, isNew: Bool) {
        self.store = store
        isOn = store?.object(forKey: "tutorialOn") as? Bool ?? (store != nil && isNew)
        now.step = Step(rawValue: store?.integer(forKey: "tutorialStep") ?? 0) ?? .color
        // Back from a reopen: if that switch is still off, it needs more help.
        now.asked = now.step == .see ? store?.string(forKey: "tutorialAsked").flatMap(Card.init) : nil
        now.stuck = now.asked != nil
        if isOn { store?.set(true, forKey: "tutorialOn") }
    }

    // MARK: From screen to screen

    /// The screens this person sees.
    static func steps(needsSee: Bool, control: Bool, cant: Bool) -> [Step] {
        Step.allCases.filter { s in
            switch s {
            case .color, .pick, .done: true
            case .see: needsSee || cant
            case .nudge, .promise: !cant   // both need the AI
            case .ask: control
            }
        }
    }

    var steps: [Step] {
        guard let model else { return Step.allCases }
        let p = model.permissions
        return Self.steps(needsSee: now.step.rawValue <= Step.pick.rawValue ? Self.card(p) != nil : needsSee, control: model.control.level != .off, cant: p.cantThink)
    }

    func restart() { withAnimation(.snappy) { isOn = true }; go(to: .color) }

    func go(to s: Step) {
        leave()
        askedAt = nil
        withAnimation(.snappy) { now = Now(step: s, micOff: now.micOff) }
        store?.set(true, forKey: "tutorialOn"); store?.set(s.rawValue, forKey: "tutorialStep"); store?.removeObject(forKey: "tutorialAsked")
    }

    func next() {
        let all = steps
        if now.step == .pick { needsSee = all.contains(.see) }
        if let n = all.first(where: { $0.rawValue > now.step.rawValue }) { go(to: n) } else { finish() }
    }

    func back() { if let b = steps.last(where: { $0.rawValue < now.step.rawValue }) { go(to: b) } }

    /// `seen`: the companion's first words in its corner wait if you can't see them now.
    func finish(seen: Bool = true) {
        leave()
        withAnimation(.snappy) { isOn = false }
        store?.set(false, forKey: "tutorialOn"); store?.set(0, forKey: "tutorialStep"); store?.removeObject(forKey: "tutorialAsked")
        model?.tips.start()
        OpenAtLogin.firstTime()
        model?.tab = .today
        model?.companion.moveIn(seen: seen)
    }

    /// Nothing of a screen stays behind: not the practice bar, the open microphone or the practice reminder.
    private func leave() {
        if now.practice == .showing { now.practice = .ready; BubbleController.shared.dismiss(kind: .nudge) }
        if now.promise == .sent { now.promise = .asked }   // still being written: don't write it any more
        if now.step == .ask, TopBar.shared.isShown { model?.control.endConversation() }
        tidyUp()
    }

    func shown() {
        visible = true
        guard watch == nil else { return }
        watch = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.opened(app.bundleIdentifier) }
        }
    }

    /// The window was closed. On the last screen there's nothing left to do, so that counts as finished; earlier keeps your place.
    func hidden() {
        visible = false
        if let watch { NSWorkspace.shared.notificationCenter.removeObserver(watch) }
        watch = nil
        guard isOn else { return }
        if now.step == .done { finish(seen: false) } else { leave() }
    }

    /// Tether is quitting: the practice reminder goes, and the last screen counts as finished.
    func quitting() {
        if isOn, now.step == .done { finish(seen: false) } else { tidyUp() }
    }

    /// Once a second while it's on screen.
    func tick(_ time: Date = Date()) {
        guard let p = model?.permissions else { return }
        if now.step == .see, let a = now.asked {
            if Self.card(p) != a {
                store?.removeObject(forKey: "tutorialAsked"); askedAt = nil
                withAnimation(.snappy) { now.asked = nil; now.stuck = false }
                model?.companion.hop()
            } else if !now.stuck, let t = askedAt, time.timeIntervalSince(t) >= 20 { withAnimation(.snappy) { now.stuck = true } }
        }
        if now.step == .ask, !AppModel.isTest {
            let off = [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .audio))
            if off != now.micOff { withAnimation(.snappy) { now.micOff = off } }
        }
        if now.step == .promise, now.promise == .refused, list?.ready() == true { sendPromise() }
    }

    // MARK: See

    /// The next switch to ask for. A Mac that can't run the AI only needs the first.
    static func card(_ p: AppModel.Permissions) -> Card? {
        if !p.accessibility { return .ax }
        if p.cantThink { return nil }
        if !p.screen { return .screen }
        return !p.model && p.missing == .off ? .ai : nil
    }

    func turnOn(_ c: Card, now time: Date = Date()) {
        // Saved first: turning on Screen Recording may quit Tether.
        store?.set(c.rawValue, forKey: "tutorialAsked")
        askedAt = time
        withAnimation(.snappy) { now.asked = c; now.stuck = false }
        if !AppModel.isTest, let model { SetupSteps.all(model).first { $0.id == c.rawValue }?.grant() }
    }

    // MARK: The pretend nudge

    /// Always the same made-up task, and no button does anything but answer.
    var practiceBar: Bubble {
        let answers = ["Back to it", "It's for Lab report", "Something else…", "\(AppModel.breakMinutes) min break"].enumerated().map { i, label in
            BubbleAction(label: label, primary: i == 0, keeps: i == 2 && !AppModel.isTest) { [weak self] in
                // This one lets you type, here too. Nothing is kept.
                if i == 2, !AppModel.isTest { BubbleController.shared.ask(BubbleAsk(choices: []) { [weak self] _ in self?.answered() }) } else { self?.answered() }
            }
        }
        return Bubble(kind: .nudge, title: "Practice · Lab report", message: "YouTube can wait. Back to your lab report?", actions: answers, seconds: 60,
                      onClose: { [weak self] in self?.barClosed() }, lingers: true)
    }

    func showPractice() {
        withAnimation(.snappy) { now.practice = .showing }
        if !AppModel.isTest { BubbleController.shared.show(practiceBar) }
    }

    /// The same buttons from the keyboard: 1 to 4. A bar never takes the keyboard by itself.
    func press(_ i: Int) {
        guard now.step == .nudge, now.practice == .showing, practiceBar.actions.indices.contains(i) else { return }
        let a = practiceBar.actions[i]
        if !a.keeps { BubbleController.shared.dismiss(kind: .nudge) }
        a.run()
    }

    func answered() {
        guard now.step == .nudge else { return }
        withAnimation(.snappy) { now.practice = .answered }
        model?.companion.hop()
        if !AppModel.isTest, store != nil, NSApp?.isActive == false { AppDelegate.openHome?() }
    }

    private func barClosed() { if now.step == .nudge, now.practice == .showing { withAnimation(.snappy) { now.practice = .missed } } }

    // MARK: Asking for something

    func talk() { withAnimation(.snappy) { now.typing = false }; model?.control.openBar() }
    func type() { withAnimation(.snappy) { now.typing = true }; model?.control.openBar(typing: true) }

    func opened(_ bundle: String?) {
        guard isOn, visible, now.step == .ask, !now.opened, bundle == "com.apple.calculator" else { return }
        withAnimation(.snappy) { now.opened = true }
        model?.companion.hop()
        // Long enough to see that it opened, then back here.
        guard !AppModel.isTest else { return }
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            guard isOn, now.step == .ask else { return }
            model?.control.endConversation(); AppDelegate.openHome?()
        }
    }

    // MARK: The pretend promise

    func sendPromise() {
        withAnimation(.snappy) { now.promise = .sent }
        Task {
            guard let list else { return }
            if !list.ready() { await list.ask(); model?.refreshPermissions() }
            try? await Task.sleep(for: .seconds(0.6))
            guard now.step == .promise, now.promise == .sent else { return }
            guard list.ready() else { return withAnimation(.snappy) { now.promise = .refused } }
            tidyUp()
            guard let id = list.add() else { return withAnimation(.snappy) { now.promise = .failed } }
            store?.set(id, forKey: "practiceReminder")
            withAnimation(.snappy) { now.promise = .added }
            model?.companion.hop()
        }
    }

    /// The practice reminder never stays in your Reminders, also if Tether was quit halfway.
    func tidyUp() {
        guard let list, let id = store?.string(forKey: "practiceReminder") else { return }
        if list.remove(id) { store?.removeObject(forKey: "practiceReminder") }
    }

    func turnOnMessages() {
        withAnimation(.snappy) { now.diskAsked = true }
        if !AppModel.isTest, let model { SetupSteps.all(model).first { $0.id == "disk" }?.grant() }
    }

    // MARK: Words

    var words: Words { Self.words(now, model?.permissions ?? .init(), running: model?.isRunning ?? true) }

    static func words(_ now: Now, _ p: AppModel.Permissions, running: Bool) -> Words {
        switch now.step {
        case .color: return Words(big: "First, pick a color.", small: "Everything after this wears it. You can change it any time in Settings.")
        case .done: return Words(big: "You're all set.", small: "I live in your menu bar, at the top of your screen. Go and work. I'll speak up only when it helps.")
        case .pick: return Words(big: "Hi, I'm Tether.", small: "Pick your companion. It shows you around and stays with you.")
        case .see:
            let cant = "This Mac can't run Apple Intelligence, so I can't tell what you're working on or spot promises. I can still do things when you ask."
            if card(p) != nil {
                let left = [!p.accessibility, !p.screen && !p.cantThink, !p.model && p.missing == .off].filter { $0 }.count
                let big = ["One switch", "Two switches", "Three switches"][max(1, left) - 1] + ", and I can help."
                return Words(big: big, small: p.cantThink ? cant : "", more: downloading(p))
            }
            if p.cantThink { return Words(big: "I can help when you ask.", small: cant) }
            return Words(big: "Now I can see what you're working on.", small: "You can change this any time in Settings.", more: downloading(p))
        case .nudge:
            let big = "When you drift off, I'll ask."
            switch now.practice {
            case .ready: return Words(big: big, small: "Let's pretend: you're writing a lab report and you open YouTube.")
            case .showing: return Words(big: big, small: "Look at the top of your screen and pick an answer, or press 1, 2, 3 or 4.")
            case .missed: return Words(big: big, small: "It went away. That's fine.")
            case .answered:
                return Words(big: "Always tell me the truth.", small: "“It's for…” ties the page to your task. “Something else…” lets you type what you're really doing. I believe you and remember it.",
                             more: "This was practice, so nothing was saved. " + (card(p) == nil ? "For real, I wait 30 seconds first." : "For real, this needs the switches you skipped. They're in Settings."))
            }
        case .ask:
            if now.opened { return Words(big: "That's how you ask.", small: "From anywhere: hold Control and Option, and press T.") }
            if !running { return Words(big: "I'm paused right now.", small: "Start me again, and you can ask me things.") }
            let big = "Need something? Just ask."
            if now.typing { return Words(big: big, small: "Type “Open Calculator” in the bar at the top, then press Return.") }
            if now.micOff { return Words(big: big, small: "The microphone is off. You can type instead.") }
            return Words(big: big, small: "Press Talk and say “Open Calculator”. If your Mac asks for the microphone, say yes.")
        case .promise:
            let big = "Promise something."
            switch now.promise {
            case .asked: return Words(big: big, small: "Just pretend. Press your reply.")
            case .sent: return Words(big: big, small: p.reminders ? "Writing it down…" : "Say yes, so I can write it down.")
            case .added: return Words(big: "I wrote it down.", small: "I'll delete this practice one again.")
            case .refused: return Words(big: big, small: "I can't write it down without Reminders.")
            case .failed: return Words(big: big, small: "That didn't save. You can skip this.")
            }
        }
    }

    /// The heart of the truth screen.
    static let truth = "If you say YouTube is for your lab report and it isn't, my second brain learns something wrong, and I stop asking there."

    private static func downloading(_ p: AppModel.Permissions) -> String? {
        !p.model && p.missing == .downloading ? "Your Mac is still downloading its AI. I'll start by myself when it's done." : nil
    }

    static func about(_ c: Card, _ now: Now) -> (title: String, text: String, help: String?) {
        let asked = now.asked == c
        let need: PermissionNeed = switch c { case .ax: .ax; case .screen: .screen; case .ai: .ai }
        let help = asked && now.stuck ? need.help + (c == .ai ? "" : " Press Not now.") : nil
        switch c {
        case .ax: return ("Accessibility", asked ? "Find Tether in the list and switch it on. Your Mac may ask for your password." : "Shows me which window you're in, and lets me click and type when you ask.", help)
        case .screen: return ("Screen Recording", asked ? "Switch on Tether in the list. If your Mac offers Quit & Reopen, press it. You'll come back right here." : "I read the words in the window you're using. No pictures are kept, and I skip password apps like 1Password.", help)
        case .ai: return ("Apple Intelligence", asked ? "Switch on Apple Intelligence, then come back." : "I think with the AI built into your Mac.", help)
        }
    }

    /// For drawing a screen without doing it (--viewshot).
    func pretend(_ n: Now) { isOn = true; now = n }
}

// MARK: - On screen

struct TutorialView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var tutorial: Tutorial
    /// Where the companion's feet are; it's drawn by HomeView, so it can walk on to its corner.
    let under: CGFloat
    @ObservedObject private var look = Look.shared
    @Environment(\.sky) private var sky
    private let poll = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    init(model: AppModel, under: CGFloat) { self.model = model; tutorial = model.tutorial; self.under = under }

    private var now: Tutorial.Now { tutorial.now }

    var body: some View {
        let words = tutorial.words
        VStack(spacing: 0) {
            progress.padding(.top, 22).frame(height: now.step == .color ? 74 : under + 12, alignment: .top)   // no companion yet on the first
            VStack(spacing: 10) {
                Text(words.big).font(.system(size: 44, design: .serif)).lineLimit(1).minimumScaleFactor(0.7).accessibilityAddTraits(.isHeader)
                if !words.small.isEmpty { small(words.small) }
            }
            VStack(spacing: 18) {
                screen
                if let m = words.more { Text(m).font(.system(size: 17)).foregroundStyle(sky.soft).frame(maxWidth: 580).fixedSize(horizontal: false, vertical: true) }
                buttons
            }
            .padding(.top, 22)
            Spacer(minLength: 0)
            footer
        }
        .padding(.horizontal, 32)
        .multilineTextAlignment(.center)
        .onAppear { model.refreshPermissions(); tutorial.shown(); tutorial.tick() }
        .onDisappear { tutorial.hidden() }
        .onReceive(poll) { _ in model.refreshPermissions(); tutorial.tick() }
        .onChange(of: spoken) { AccessibilityNotification.Announcement(spoken).post() }
        .background {
            if now.step == .nudge, now.practice == .showing {
                ForEach(0..<4, id: \.self) { i in Button("") { tutorial.press(i) }.keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: []) }.opacity(0).accessibilityHidden(true)
            }
        }
    }

    /// Everything that changes on a screen, for VoiceOver.
    private var spoken: String {
        guard now.step == .see, let c = Tutorial.card(model.permissions) else { return tutorial.words.spoken }
        let a = Tutorial.about(c, now)
        return [tutorial.words.spoken, a.title + ".", a.text, a.help ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private var progress: some View {
        let all = tutorial.steps.filter { $0 != .done }, here = all.firstIndex(of: now.step) ?? all.count - 1
        return HStack(spacing: 7) {
            ForEach(Array(all.enumerated()), id: \.element) { i, _ in Capsule().fill(i <= here ? sky.ink : sky.ink.opacity(0.18)).frame(width: 40, height: 4) }
        }
        .opacity(now.step == .done ? 0 : 1)
        .accessibilityElement().accessibilityLabel("Step \(here + 1) of \(all.count)").accessibilityHidden(now.step == .done)
    }

    private func small(_ s: String) -> some View { Text(s).font(.system(size: 18)).foregroundStyle(sky.soft).frame(maxWidth: 600).fixedSize(horizontal: false, vertical: true) }

    // MARK: What's in the middle

    @ViewBuilder private var screen: some View {
        switch now.step {
        case .color: colors
        case .done: EmptyView()
        case .pick: icons; appIcon
        case .see: if let c = Tutorial.card(model.permissions) { card(c) }
        case .nudge:
            if now.practice == .answered {
                Text(Tutorial.truth).font(.system(size: 18, weight: .medium)).lineSpacing(3).fixedSize(horizontal: false, vertical: true).frame(width: 520).skyCard(20)
            }
        case .ask: if now.opened { KeyCaps(big: true).padding(.vertical, 6) }
        case .promise: chat
        }
    }

    private var colors: some View {
        VStack(spacing: 22) {
            ColorWheel(look: look).frame(width: 204, height: 204)
            HStack(spacing: 14) {
                ForEach(Look.presets, id: \.name) { p in
                    let mine = look.hue == p.hue && (p.hue == nil || look.strength == p.strength)
                    Button { withAnimation(.easeInOut(duration: 0.4)) { look.strength = p.strength; look.hue = p.hue } } label: {
                        Circle().fill(p.hue.map { AnyShapeStyle(Color(hue: $0, saturation: p.strength * 0.72, brightness: 0.93)) } ?? AnyShapeStyle(LinearGradient(colors: [Color(hex: 0x9cb7e3), Color(hex: 0xfbd6ca)], startPoint: .top, endPoint: .bottom)))
                            .overlay(Circle().strokeBorder(.white, lineWidth: 3)).frame(width: 42, height: 42)
                            .overlay(Circle().strokeBorder(mine ? sky.ink : .clear, lineWidth: 3).padding(-4)).contentShape(Circle())
                    }
                    .buttonStyle(.plain).help(p.name).accessibilityLabel(p.name).accessibilityAddTraits(mine ? .isSelected : [])
                }
            }
        }
    }

    private var appIcon: some View {
        Toggle(isOn: $look.asAppIcon) {
            HStack(spacing: 8) {
                Image(nsImage: look.appIcon(size: 46)).accessibilityHidden(true)
                Text("Make this my app icon too").font(.system(size: 16, weight: .medium))
            }
            .padding(.leading, 4).contentShape(Rectangle())
        }
        .toggleStyle(.checkbox).tint(sky.accent)
    }

    private var icons: some View {
        HStack(spacing: 12) {
            ForEach(TetherIcon.allCases) { i in
                let mine = look.icon == i
                Button { pick(i) } label: {
                    VStack(spacing: 8) {
                        Image(nsImage: look.picture(i, size: 56)).frame(width: 80, height: 80)
                            .background(.white.opacity(0.88), in: .rect(cornerRadius: 20, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(mine ? sky.accent : .clear, lineWidth: 3))
                            .overlay(alignment: .topTrailing) {
                                if mine { Image(systemName: "checkmark.circle.fill").font(.system(size: 21)).symbolRenderingMode(.palette).foregroundStyle(sky.kind == .day ? .white : Color(hex: 0x1c2a44), sky.accent).offset(x: 7, y: -7) }
                            }
                        Text(i.title).font(.system(size: 15, weight: mine ? .semibold : .regular)).foregroundStyle(mine ? sky.ink : sky.soft)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel(i.title).accessibilityAddTraits(mine ? .isSelected : [])
            }
        }
        .padding(.vertical, 8)
        .background {
            // The arrow keys work without clicking a picture first.
            Group { Button("") { move(-1) }.keyboardShortcut(.leftArrow, modifiers: []); Button("") { move(1) }.keyboardShortcut(.rightArrow, modifiers: []) }.opacity(0).accessibilityHidden(true)
        }
    }

    private func pick(_ i: TetherIcon) {
        guard i != look.icon else { return }
        withAnimation(.snappy) { look.icon = i }
        model.companion.hop()
    }

    private func move(_ by: Int) {
        let all = TetherIcon.allCases, i = (all.firstIndex(of: look.icon) ?? 0) + by
        if all.indices.contains(i) { pick(all[i]) }
    }

    private func card(_ c: Tutorial.Card) -> some View {
        let a = Tutorial.about(c, now)
        return VStack(alignment: .leading, spacing: 7) {
            Text(a.title).font(.system(size: 18, weight: .semibold))
            Text(a.text).font(.system(size: 16)).fixedSize(horizontal: false, vertical: true)
            if let h = a.help { Text(h).font(.system(size: 15)).foregroundStyle(sky.soft).fixedSize(horizontal: false, vertical: true).padding(.top, 5) }
        }
        .multilineTextAlignment(.leading).frame(width: 480, alignment: .leading).skyCard(20)
        .id(c).transition(.opacity)
    }

    private var chat: some View {
        VStack(spacing: 10) {
            HStack { bubble("can you bring the battery?", mine: false); Spacer(minLength: 90) }
            HStack {
                Spacer(minLength: 90)
                if now.promise == .asked {
                    Button { tutorial.sendPromise() } label: { HStack(spacing: 8) { Text("I'll bring it tomorrow"); Image(systemName: "arrow.up.circle.fill") } }.buttonStyle(PillButton(main: true)).keyboardShortcut(.defaultAction)
                } else { bubble("I'll bring it tomorrow", mine: true) }
            }
            if now.promise == .added {
                HStack(spacing: 12) {
                    Image(systemName: "checklist").font(.system(size: 18)).foregroundStyle(sky.accent)
                    Text("Bring the battery").font(.system(size: 16, weight: .semibold))
                    Spacer()
                    Text("Tomorrow").font(.system(size: 15)).foregroundStyle(sky.soft)
                }
                .skyCard(12).transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(width: 440).skyCard(16)
    }

    private func bubble(_ s: String, mine: Bool) -> some View {
        Text(s).font(.system(size: 15)).multilineTextAlignment(.leading).foregroundStyle(mine ? (look.hue == nil ? .white : Color(hex: 0x1c2a44)) : sky.ink).padding(.horizontal, 15).padding(.vertical, 9)
            .background(mine ? (look.hue == nil ? Color(hex: 0x3a6cc4) : look.color) : sky.pill, in: .rect(cornerRadius: 18, style: .continuous))
    }

    /// Optional, and only once the promise worked.
    private var messages: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Do this with my real Messages").font(.system(size: 16, weight: .semibold))
                Text(now.diskAsked ? "Switch on Tether in the list, then press Reopen." : "Lets me read Messages to spot what you promise and what people ask of you. English only for now.").font(.system(size: 15)).foregroundStyle(sky.soft).fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 6)
            if now.diskAsked { Button("Reopen Tether") { tutorial.next(); SetupSteps.relaunch() }.buttonStyle(PillButton(small: true)) }
            else { Button("Turn on") { tutorial.turnOnMessages() }.buttonStyle(PillButton(small: true)) }
        }
        .frame(width: 440).skyCard(16)
    }

    // MARK: Buttons

    private func main(_ s: String, _ run: @escaping () -> Void) -> some View { Button(s, action: run).buttonStyle(PillButton(main: true)).keyboardShortcut(.defaultAction) }
    private func other(_ s: String, _ run: @escaping () -> Void) -> some View { Button(s, action: run).buttonStyle(PillButton()) }
    private var next: some View { main("Next") { tutorial.next() } }

    @ViewBuilder private var buttons: some View {
        switch now.step {
        case .color: main("Use this color") { tutorial.next() }
        case .done: main("Start using Tether") { tutorial.next() }
        case .pick: main("Next") { look.seenPicker = true; tutorial.next() }
        case .see:
            if let c = Tutorial.card(model.permissions) {
                HStack(spacing: 10) {
                    main(now.asked == c && !now.stuck ? "Show the list again" : "Turn on") { tutorial.turnOn(c) }
                    if c == .screen, now.asked == c { other("It's on. Reopen Tether") { SetupSteps.relaunch() } }
                }
            } else { next }
        case .nudge:
            switch now.practice {
            case .ready: main("Show me") { tutorial.showPractice() }
            case .showing: EmptyView()
            case .missed: HStack(spacing: 10) { main("Show it again") { tutorial.showPractice() }; other("Go on") { tutorial.answered() } }
            case .answered: main("Got it") { tutorial.next() }
            }
        case .ask:
            if now.opened { next } else if !model.isRunning { main("Start watching") { model.start() } } else {
                HStack(spacing: 10) {
                    if now.micOff {
                        main("Type it instead") { tutorial.type() }
                        other("Turn on the microphone") { model.openSettings("Privacy_Microphone") }
                    } else {
                        main("Talk") { tutorial.talk() }
                        other("Type it instead") { tutorial.type() }
                    }
                }
            }
        case .promise:
            switch now.promise {
            case .asked, .sent, .failed: EmptyView()
            case .refused: main("Turn on Reminders") { model.requestReminders() }
            case .added:
                if !model.permissions.fullDisk { messages }
                next
            }
        }
    }

    /// This screen's one thing is done, so there's nothing left to put off.
    private var done: Bool {
        switch now.step {
        case .color, .pick, .done: true
        case .see: Tutorial.card(model.permissions) == nil
        case .nudge: now.practice == .answered
        case .ask: now.opened
        case .promise: now.promise == .added
        }
    }

    private var footer: some View {
        HStack {
            if now.step != .color { other("Back") { tutorial.back() } }
            Spacer()
            if !done { other("Not now") { tutorial.next() }.keyboardShortcut(.cancelAction) }
        }
        .padding(.bottom, 22).frame(height: 60, alignment: .bottom).frame(maxWidth: 1180)
    }
}
