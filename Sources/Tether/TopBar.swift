import AppKit
import SwiftUI

/// Everything Tether puts at the top middle of the screen, under each other: the bar, a nudge or question, the answer.
@MainActor
enum TopStack {
    static func screen() -> NSScreen {
        if let s = [TopBar.shared.panel, BubbleController.shared.panel, AnswerCard.shared.panel].compactMap({ $0?.screen }).first { return s }
        return NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// Where the top edge of a panel goes. Every panel has the same see-through margin around what you see.
    nonisolated static func top(under above: NSRect?, visible: NSRect, margin: CGFloat, gap: CGFloat = 8) -> CGFloat {
        above.map { $0.minY + 2 * margin - gap } ?? visible.maxY + margin - 6
    }

    static func put(_ p: NSPanel, under above: NSRect?, size: NSSize? = nil, on s: NSScreen) {
        let size = size ?? p.frame.size
        let tabs: CGFloat = above == nil && homeFills(s) ? 50 : 0
        let r = NSRect(x: (s.visibleFrame.midX - size.width / 2).rounded(), y: top(under: above, visible: s.visibleFrame, margin: BubbleController.margin) - tabs - size.height, width: size.width, height: size.height)
        if r != p.frame { p.setFrame(r, display: true) }
    }

    /// Tether's own window in full screen: its tabs are where the bar would go.
    static func homeFills(_ s: NSScreen) -> Bool {
        NSApp.windows.contains { $0.identifier?.rawValue.hasPrefix("home") == true && $0.styleMask.contains(.fullScreen) && $0.isOnActiveSpace && $0.screen == s }
    }

    static func arrange() {
        let s = screen()
        var above: NSRect?
        for p in [TopBar.shared.panel, BubbleController.shared.panel, AnswerCard.shared.panel].compactMap({ $0 }) { put(p, under: above, on: s); above = p.frame }
    }

    static func dress(_ p: NSPanel) {
        p.isReleasedWhenClosed = false   // ARC owns it; AppKit releasing it too crashed the app
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
    }

    /// Tether is about to click something that one of its own bars covers: lets that click through.
    static func stepAside(at p: CGPoint) -> Bool {
        let spot = NSPoint(x: p.x, y: (NSScreen.screens.first?.frame.height ?? 0) - p.y)
        let mine = [TopBar.shared.panel, BubbleController.shared.panel, AnswerCard.shared.panel].compactMap { $0 }.filter { $0.frame.contains(spot) }
        guard !mine.isEmpty else { return false }
        mine.forEach { $0.ignoresMouseEvents = true }
        Task { try? await Task.sleep(for: .milliseconds(400)); mine.forEach { $0.ignoresMouseEvents = false } }
        return true
    }
}

/// The bar ⌃⌥T opens: what you're on, what's next, and a row to ask. Once you say or type something only that row stays.
/// Never takes the keyboard by itself, so typing goes to your app until you click in it.
@MainActor
final class TopBar: ObservableObject {
    static let shared = TopBar()
    private(set) var panel: NSPanel?
    /// Only the row to ask in.
    @Published private(set) var small = false
    /// Counts up when the row should get the keyboard.
    @Published private(set) var typing = 0
    @Published var fixing = false
    var hovered = false
    /// Opened for one thing you typed elsewhere, so it leaves when that's done.
    private var passing = false
    private var leave: Task<Void, Never>?

    static let width: CGFloat = 540

    func show(_ model: AppModel, small: Bool = false, passing: Bool = false) {
        hide()
        self.small = small; self.passing = passing; fixing = false; hovered = false
        let host = NSHostingView(rootView: TopBarView(model: model, bar: self).onGeometryChange(for: CGSize.self, of: \.size) { [weak self] in self?.fit($0) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top))
        host.sizingOptions = []
        let size = NSHostingView(rootView: TopBarView(model: model, bar: self)).fittingSize
        let p = CommandBar.KeyPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        TopStack.dress(p)
        p.contentView = host
        TopStack.put(p, under: nil, on: TopStack.screen())
        p.orderFrontRegardless()
        panel = p
        TopStack.arrange()
    }

    private func fit(_ size: CGSize) {
        guard let p = panel, size.height > 10 else { return }
        TopStack.put(p, under: nil, size: size, on: p.screen ?? TopStack.screen())
        TopStack.arrange()
    }

    var isShown: Bool { panel != nil }
    /// You're reading it, pointing at it or typing in it.
    var inUse: Bool { isShown && (!small || fixing || hovered || panel?.isKeyWindow == true) }

    func shrink() { if isShown, !small { withAnimation(.snappy(duration: 0.25)) { small = true; fixing = false } } }

    func type() { takeKeys(); typing += 1 }
    func takeKeys() { panel?.makeKey() }

    /// Gives the keyboard back to your app after you've typed something here.
    func letGo() {
        guard let p = panel, p.isKeyWindow else { return }
        p.makeFirstResponder(nil)
        p.orderOut(nil); p.orderFrontRegardless()
    }

    /// Away a few seconds after a single job, unless you've started using it.
    func leaveSoon(unless busy: @escaping () -> Bool) {
        guard passing else { return }
        leave?.cancel()
        leave = Task { try? await Task.sleep(for: .seconds(4)); if !Task.isCancelled, !busy(), !inUse { hide() } }
    }

    func hide() { leave?.cancel(); passing = false; guard let p = panel else { return }; panel = nil; p.close(); TopStack.arrange() }

    /// For drawing it without a panel (--viewshot).
    func pretend(small s: Bool, fixing f: Bool = false) { small = s; fixing = f }
}

struct TopBarView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var bar: TopBar
    @ObservedObject private var control: ControlEngine
    @ObservedObject private var day: DayBook
    @ObservedObject private var notifier: ReminderNotifier

    init(model: AppModel, bar: TopBar) { self.model = model; self.bar = bar; control = model.control; day = model.day; notifier = model.notifier }

    private let sky = SkyColors.glass

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !bar.small { top }
            if control.level != .off || bar.small { AskRow(voice: control.voice, control: control, bar: bar, bare: bar.small) }
            if !bar.small, !bar.fixing { columns }
        }
        .padding(bar.small ? 0 : 18)
        .frame(width: TopBar.width)
        .background(.black.opacity(0.42), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .padding(BubbleController.margin)
        .fixedSize()
        .onHover { bar.hovered = $0 }
        .under(sky)
        .environment(\.controlActiveState, .key)
    }

    @ViewBuilder private var top: some View {
        let line = TaskLine(model)
        HStack(spacing: 13) {
            Image(nsImage: Look.shared.picture(size: 28)).frame(width: 42, height: 42).background(.white.opacity(0.94), in: Circle()).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(line.small).font(.system(size: 12, weight: .medium)).foregroundStyle(sky.soft)
                Text(line.big).font(.system(size: 21, design: .serif)).lineLimit(1).minimumScaleFactor(0.7)
            }
            Spacer(minLength: 8)
            switch line.fix {
            case .notRight: if !bar.fixing { Button("Not right?") { withAnimation(.snappy(duration: 0.25)) { bar.fixing = true } }.buttonStyle(PillButton(small: true)) }
            case .none, .wait: EmptyView()
            case .endBreak: Button("End the break") { model.endBreak() }.buttonStyle(PillButton(small: true))
            case .start: Button("Start watching") { model.start() }.buttonStyle(PillButton(small: true))
            case .permission(let id): Button("Turn it on") { control.endConversation(); SetupSteps.all(model).first { $0.id == id }?.grant() }.buttonStyle(PillButton(small: true))
            }
            if !bar.fixing { Button { control.endConversation() } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(sky.soft).frame(width: 24, height: 24).contentShape(Rectangle()) }
                .buttonStyle(.plain).help("Close (\(HotKey.words))").accessibilityLabel("Close") }
        }
        if bar.fixing { NotRightView(model: model) { withAnimation(.snappy(duration: 0.25)) { bar.fixing = false }; bar.letGo() } }
    }

    private var columns: some View {
        HStack(alignment: .top, spacing: 22) {
            VStack(alignment: .leading, spacing: 9) {
                Text("Coming up").font(.system(size: 12, weight: .semibold)).foregroundStyle(sky.soft)
                if notifier.coming.isEmpty { Text("Nothing to remember").font(.system(size: 13)) } else { ComingList(notifier: notifier, most: 3, compact: true) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 9) {
                Text("Today").font(.system(size: 12, weight: .semibold)).foregroundStyle(sky.soft)
                let lanes = day.log.lanes(most: 3)
                if lanes.isEmpty { Text("Your day fills in as you work").font(.system(size: 13)) }
                ForEach(lanes) { l in
                    HStack { Text(l.name.asTitle).font(.system(size: 13, weight: .medium)).lineLimit(1); Spacer(minLength: 6); Text(DayLog.spoken(l.seconds)).font(.system(size: 12.5)).monospacedDigit().foregroundStyle(sky.soft).fixedSize() }
                }
                Button("Open the map") { open(.map) }.buttonStyle(.plain).underline().font(.system(size: 13, weight: .medium)).padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 4)
    }

    private func open(_ t: HomeTab) { model.tab = t; control.endConversation(); AppDelegate.openHome?() }
}

/// Shows that Tether is listening and what it heard; click in it to type instead.
struct AskRow: View {
    @ObservedObject var voice: VoiceSession
    @ObservedObject var control: ControlEngine
    @ObservedObject var bar: TopBar
    /// The whole bar is this row, so it has the stop and close buttons and no edge of its own.
    let bare: Bool
    @State private var typed = ""
    @FocusState private var typing: Bool

    var body: some View {
        HStack(spacing: 12) {
            if bare { Image(nsImage: Look.shared.picture(size: 21)).frame(width: 32, height: 32).background(.white.opacity(0.94), in: Circle()).accessibilityHidden(true) }
            Button { control.toggleMicrophone() } label: {
                Image(systemName: voice.isOn ? "waveform" : "mic.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .symbolEffect(.variableColor.iterative, isActive: voice.state == .listening)
                    .foregroundStyle(voice.state == .listening ? Color(hex: 0xd3c4ff) : .white.opacity(0.8))
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .help(voice.isOn ? "Stop listening" : "Talk").accessibilityLabel(voice.isOn ? "Stop listening" : "Talk")
            ZStack(alignment: .leading) {
                if typed.isEmpty {
                    Text(text)
                        .font(.system(size: text.count > 48 ? 13 : 15, weight: .medium))
                        .foregroundStyle(.white.opacity(voice.words.isEmpty ? 0.8 : 1))
                        .lineLimit(2).truncationMode(.head)
                        .allowsHitTesting(false)
                }
                TextField("", text: $typed)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white)
                    .focused($typing)
                    .onSubmit {
                        let t = typed.trimmingCharacters(in: .whitespaces)
                        typed = ""; typing = false
                        control.typed(t)
                    }
                    .accessibilityLabel("Ask or tell Tether anything")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if control.busy {
                Button { control.stop(byUser: true) } label: { Image(systemName: "stop.fill").frame(width: 26, height: 26).contentShape(Rectangle()) }.help("Stop (Esc twice)").accessibilityLabel("Stop")
            }
            if bare {
                Button { control.endConversation() } label: { Image(systemName: "xmark").frame(width: 26, height: 26).contentShape(Rectangle()) }.help("Close (\(HotKey.words))").accessibilityLabel("Close")
            } else { KeyCaps() }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, bare ? 13 : 14)
        .frame(height: bare ? 58 : 50)
        .background(bare ? .clear : .white.opacity(0.14), in: Capsule(style: .circular))
        .overlay(Capsule(style: .circular).strokeBorder(bare ? .clear : .white.opacity(0.25)))
        .onChange(of: voice.words) { if !voice.words.isEmpty { bar.shrink() } }
        .onChange(of: typed) { if !typed.isEmpty { control.voice.keepAlive(); bar.shrink() } }
        .onChange(of: control.busy) { if control.busy { bar.shrink() } }
        .onChange(of: bar.typing) { typing = true }
        .onAppear { if bar.typing > 0, !voice.isOn { typing = true } }
    }

    var text: String {
        switch voice.state {
        case .problem(let p): p
        case .starting: "Getting ready…"
        case .off: control.canThink ? "Type to ask, or press the microphone." : "Type what you want done, or press the microphone."
        case .listening: voice.words.isEmpty ? control.canThink ? "Listening. Ask or tell Tether anything." : "Listening. Say or type what you want done." : voice.words
        }
    }
}
