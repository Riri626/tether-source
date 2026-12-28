import AppKit
import SwiftUI

// MARK: - Bubble (the pop-up nudge)

struct BubbleAction: Identifiable {
    let id = UUID()
    let label: String
    var primary = false
    /// The bar stays: the button turns it into something else.
    var keeps = false
    let run: () -> Void
}

/// “Something else…”: a field to type what you're doing in, and a few likely names.
struct BubbleAsk {
    let choices: [String]
    let save: (String) -> Void
}

struct Bubble {
    enum Kind { case nudge, reminder, praise, info, advice, due, control }
    var kind: Kind
    var title: String
    var message: String
    var actions: [BubbleAction] = []
    var seconds: Double = 12
    /// Runs once when the bar goes away for any reason, after a button's own action.
    var onClose: (() -> Void)?
    /// A whole command or address, shown exactly as it is; long ones scroll.
    var detail: String?
    var warning: String?
    /// Stays its whole time, also after the pointer has been on it.
    var lingers = false
    /// The seconds until Tether takes you back, under the message.
    var back: BackClock?

    /// Reminders and questions wait their turn; nothing may knock them off the screen.
    @MainActor var mustBeSeen: Bool { kind == .due || kind == .reminder || isQuestion || back?.at != nil }
    var isQuestion = false
    /// A quiet line under the message.
    var note: String?
    /// Stays until you close it, press a button or `dismiss` takes it away; for a bar that says what to do somewhere else.
    var stays = false
    /// The field instead of the buttons.
    var ask: BubbleAsk?
    let id = UUID()
}

/// Can't get the keyboard until you choose to type in it, so a bar never takes your typing.
final class BubblePanel: NSPanel {
    var typing = false
    var onEscape: (() -> Void)?
    /// You came to type (true) or went to another window (false).
    var onKeys: ((Bool) -> Void)?
    override var canBecomeKey: Bool { typing }
    override func becomeKey() { super.becomeKey(); onKeys?(true) }
    override func resignKey() { super.resignKey(); onKeys?(false) }
    override func sendEvent(_ e: NSEvent) {
        // Esc first ends a half-typed Chinese or Japanese word, as everywhere.
        if typing, e.type == .keyDown, e.keyCode == 53, (firstResponder as? NSTextView)?.hasMarkedText() != true { onEscape?(); return }
        super.sendEvent(e)
    }
}

@MainActor
final class BubbleController {
    static let shared = BubbleController()
    private(set) var panel: BubblePanel?
    private var hideTask: Task<Void, Never>?
    private var current: Bubble?
    private var waiting: [Bubble] = []

    /// Width of the bar; the panel is a bit larger so the glass's shadow isn't clipped.
    static let barWidth: CGFloat = 560
    static let margin: CGFloat = 24

    /// A bar is up that others have to wait for.
    var isHeld: Bool { current?.mustBeSeen == true }
    /// You're typing in one.
    var isAsking: Bool { current?.ask != nil }

    func show(_ bubble: Bubble) {
        if let current, current.mustBeSeen {
            // A focus nudge that has to wait would be out of date by the time it showed.
            if bubble.mustBeSeen, bubble.back == nil { waiting.append(bubble) } else { bubble.onClose?() }
            return
        }
        dismiss(animated: false)
        current = bubble
        let state = BarState()
        let host = host(bubble, state)
        let size = host.fittingSize

        let panel = BubblePanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        TopStack.dress(panel)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.contentView = host

        // Top middle, just under the menu bar, or under Tether's bar if that's open.
        TopStack.put(panel, under: TopBar.shared.panel?.frame, on: TopStack.screen())
        panel.orderFrontRegardless()
        self.panel = panel
        TopStack.arrange()
        state.shown = true

        if bubble.kind != .control { AccessibilityNotification.Announcement(bubble.title + ". " + bubble.message).post() }
        if bubble.kind == .nudge { NSSound(named: "Tink")?.play() }
        if bubble.kind == .due { NSSound(named: "Glass")?.play() }
        // A countdown takes its bar away itself.
        scheduleHide(after: bubble.seconds + (bubble.back == nil ? 0 : 2 * GoBack.grace))
    }

    private func host(_ bubble: Bubble, _ state: BarState) -> NSHostingView<GlassBar> {
        let host = NSHostingView(rootView: GlassBar(bubble: bubble, state: state,
                            close: { [weak self] in
                                // A button may have put up a new bar already; leave that one alone.
                                if self?.current?.id == bubble.id { self?.dismiss() }
                            },
                            hovering: { [weak self] inside in self?.hoverChanged(inside, seconds: bubble.seconds) }))
        host.frame.size = host.fittingSize
        return host
    }

    /// Time to think of a name after you've clicked somewhere else.
    static let askSeconds = 20.0

    /// Turns the bar that's up into a field and gives it the keyboard. It stays while you type.
    func ask(_ a: BubbleAsk) {
        guard var b = current, let panel else { return }
        hideTask?.cancel()
        b.isQuestion = true   // a new nudge or a reminder mustn't wipe out what you're typing
        b.stays = false; b.seconds = Self.askSeconds
        b.message = "What have you switched to?"; b.note = nil
        b.ask = BubbleAsk(choices: a.choices) { [weak self] name in self?.dismiss(animated: false); a.save(name) }
        current = b
        let state = BarState(); state.shown = true
        let host = host(b, state)
        // The keyboard first, so the field gets it as soon as it's there.
        panel.typing = true
        panel.makeKey()
        panel.contentView = host
        TopStack.put(panel, under: TopBar.shared.panel?.frame, size: host.fittingSize, on: panel.screen ?? TopStack.screen())
        TopStack.arrange()
        panel.onEscape = { [weak self] in self?.dismiss() }
        panel.onKeys = { [weak self] typing in if typing { self?.hideTask?.cancel() } else { self?.scheduleHide(after: Self.askSeconds) } }
    }

    /// Gives the keyboard back to the app you were in, which was in front all along.
    private func letGo(_ p: BubblePanel) {
        p.onKeys = nil; p.onEscape = nil; p.typing = false
        guard p.isKeyWindow else { return }
        p.makeFirstResponder(nil)
        p.orderOut(nil); p.orderFrontRegardless()
    }

    private func scheduleHide(after seconds: Double) {
        hideTask?.cancel()
        if current?.stays == true { return }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }

    /// The bar stays while the pointer is on it, then leaves a few seconds after.
    private func hoverChanged(_ inside: Bool, seconds: Double) {
        if current?.back?.at != nil { return }
        if inside || panel?.isKeyWindow == true { hideTask?.cancel() } else { scheduleHide(after: current?.lingers == true || current?.ask != nil ? seconds : min(4, seconds)) }
    }

    /// Takes away bars of one kind, also ones still waiting.
    func dismiss(kind: Bubble.Kind) {
        let gone = waiting.filter { $0.kind == kind }
        waiting.removeAll { $0.kind == kind }
        gone.forEach { $0.onClose?() }
        if current?.kind == kind { dismiss() }
    }

    func dismiss(animated: Bool = true) {
        hideTask?.cancel()
        guard let panel else { return }
        letGo(panel)
        self.panel = nil
        let closed = current
        current = nil
        defer {
            TopStack.arrange()
            closed?.onClose?()
            if animated, !waiting.isEmpty {
                let next = waiting.removeFirst()
                Task { try? await Task.sleep(for: .seconds(0.4)); show(next) }
            }
        }
        if animated, let host = panel.contentView as? NSHostingView<GlassBar> {
            host.rootView.state.shown = false
            Task {
                try? await Task.sleep(for: .seconds(0.35))
                panel.close()
            }
        } else {
            panel.close()
        }
    }
}

@MainActor
final class BarState: ObservableObject {
    @Published var shown = false
}

/// Omi-style notification: a clear Liquid Glass bar that drops from the top middle of the screen.
struct GlassBar: View {
    let bubble: Bubble
    @ObservedObject var state: BarState
    let close: () -> Void
    let hovering: (Bool) -> Void
    @Namespace private var glass

    var accent: Color {
        switch bubble.kind {
        case .nudge: .orange
        case .reminder: .blue
        case .praise: .green
        case .info: .white
        case .advice: .yellow
        case .due: .blue
        case .control: .purple
        }
    }

    var symbol: String {
        switch bubble.kind {
        case .nudge: "scope"
        case .reminder: "checklist"
        case .praise: "sparkles"
        case .info: "info.circle"
        case .advice: "lightbulb.max.fill"
        case .due: "bell.fill"
        case .control: "cursorarrow.rays"
        }
    }

    /// Something to read well before you answer.
    private var dark: Bool { bubble.detail != nil || bubble.ask != nil || bubble.kind == .nudge }

    static let tallest: CGFloat = 210
    /// Tall enough for all of it, up to a point.
    static func height(of detail: String) -> CGFloat {
        let lines = detail.split(separator: "\n", omittingEmptySubsequences: false).map { max(1, Int((Double($0.count) / 66).rounded(.up))) }.reduce(0, +)
        return min(CGFloat(lines) * 15.5 + 20, tallest)
    }

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 12) {
                        // Your icon, and in its corner what kind of news this is.
                        Image(nsImage: Look.shared.picture(size: 24))
                            .frame(width: 34, height: 34)
                            .background(.white.opacity(0.92), in: Circle())
                            .overlay(alignment: .bottomTrailing) {
                                Image(nsImage: Look.badge(symbol, on: NSColor(accent), ink: [.info, .advice].contains(bubble.kind) ? .black : .white))
                                    .offset(x: 4, y: 3)
                            }

                        VStack(alignment: .leading, spacing: 1) {
                            Text(bubble.title)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.9))
                            if !bubble.message.isEmpty {
                                Text(bubble.message)
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(.white)
                                    .lineLimit(bubble.detail == nil && bubble.actions.isEmpty ? 2 : 3)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if let n = bubble.note { Text(n).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.8)).padding(.top, 1) }
                            if let c = bubble.back { BackLine(clock: c).font(.system(size: 12.5, weight: .medium)).foregroundStyle(.white.opacity(0.9)) }
                        }
                        .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                        Spacer(minLength: 4)
                        Button(action: close) {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white.opacity(0.8))
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.clear.interactive(), in: Circle())
                    }
                    if let d = bubble.detail {
                        ScrollView {
                            Text(d).font(.system(size: 12.5, design: .monospaced)).foregroundStyle(.white)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12).padding(.vertical, 9)
                        }
                        .frame(height: Self.height(of: d))
                        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        if Self.height(of: d) >= Self.tallest { Text("Scroll to see all of it.").font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.75)) }
                    }
                    if let a = bubble.ask { AskField(ask: a, close: close).under(.glass).padding(.leading, 46).padding(.trailing, 4).padding(.bottom, 4) }
                    if let w = bubble.warning {
                        Label(w, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(red: 1, green: 0.72, blue: 0.35))
                            .padding(.bottom, 3)
                    }
                }
                .padding(.leading, 10).padding(.trailing, 12).padding(.vertical, 9)
                .frame(width: BubbleController.barWidth)
                .background(.black.opacity(dark ? 0.5 : 0), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                .glassEffect(dark ? .regular : .clear, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                .glassEffectID("bar", in: glass)

                if !bubble.actions.isEmpty, bubble.ask == nil {
                    Flow(spacing: 8, centered: true) {
                        ForEach(bubble.actions) { action in
                            Button { action.run(); if !action.keeps { close() } } label: {
                                Text(action.label)
                                    .font(.system(size: 12, weight: action.primary ? .semibold : .medium))
                                    .foregroundStyle(.white)
                                    .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                                    .padding(.horizontal, 14).padding(.vertical, 7)
                                    .background(action.primary ? accent.opacity(0.5) : .clear, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.clear.interactive(), in: Capsule())
                        }
                    }
                }
            }
        }
        .padding(BubbleController.margin)
        .offset(y: state.shown ? 0 : -70)
        .opacity(state.shown ? 1 : 0)
        .scaleEffect(state.shown ? 1 : 0.92, anchor: .top)
        .animation(.spring(response: 0.42, dampingFraction: 0.78), value: state.shown)
        .onHover(perform: hovering)
        // The bar never takes focus (so it can't steal your typing); draw it as active anyway,
        // otherwise macOS greys out the tinted glass.
        .environment(\.controlActiveState, .key)
    }
}

/// What you've switched to: type it, or pick one of the likely names.
struct AskField: View {
    let ask: BubbleAsk
    let close: () -> Void
    @Environment(\.sky) private var sky
    @State private var typed = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("", text: $typed, prompt: Text("Type its name").foregroundStyle(sky.soft)).textFieldStyle(.plain).font(.system(size: 14)).focused($focused).onSubmit(save)
                    .padding(.horizontal, 14).frame(height: 34).background(sky.pill, in: Capsule(style: .circular)).overlay(Capsule(style: .circular).strokeBorder(sky.pillEdge)).accessibilityLabel("What are you doing?")
                Button("Save", action: save).buttonStyle(PillButton(main: true, small: true)).disabled(NotRight.tidy(typed) == nil)
            }
            if !ask.choices.isEmpty {
                Flow(spacing: 7) { ForEach(ask.choices, id: \.self) { c in Button(NotRight.short(c.asTitle, most: 30)) { ask.save(c) }.buttonStyle(PillButton(small: true)) } }
            }
        }
        .onAppear { focused = true }
    }

    private func save() { if let t = NotRight.tidy(typed) { ask.save(t) } else { close() } }
}

// MARK: - Glow (Omi's "welcome back" border around the window)

@MainActor
enum GlowOverlay {
    private static var window: NSWindow?

    static func flash(aroundWindowOf pid: pid_t) {
        guard let rect = frontWindowFrame(pid: pid) else { return }
        window?.close()
        let pad: CGFloat = 8
        let w = NSWindow(contentRect: rect.insetBy(dx: -pad, dy: -pad), styleMask: .borderless, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.backgroundColor = .clear
        w.isOpaque = false
        w.ignoresMouseEvents = true
        w.level = .statusBar
        w.collectionBehavior = [.canJoinAllSpaces, .stationary]
        w.contentView = NSHostingView(rootView: GlowView())
        w.orderFrontRegardless()
        window = w
        Task {
            try? await Task.sleep(for: .seconds(2.6))
            w.close()
            if window === w { window = nil }
        }
    }

    private static func frontWindowFrame(pid: pid_t) -> NSRect? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        for info in list where (info[kCGWindowOwnerPID as String] as? pid_t) == pid && (info[kCGWindowLayer as String] as? Int) == 0 {
            guard let b = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"],
                  width > 100, height > 100 else { continue }
            return NSRect(x: x, y: primaryHeight - y - height, width: width, height: height)
        }
        return nil
    }
}

struct GlowView: View {
    @State private var on = false
    @State private var spin = 0.0

    var body: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(
                AngularGradient(colors: [.green, .mint, .cyan, .blue, .green], center: .center, angle: .degrees(spin)),
                lineWidth: 5
            )
            .blur(radius: 3)
            .opacity(on ? 1 : 0)
            .onAppear {
                withAnimation(.easeOut(duration: 0.4)) { on = true }
                withAnimation(.linear(duration: 2.6)) { spin = 360 }
                withAnimation(.easeIn(duration: 0.8).delay(1.8)) { on = false }
            }
    }
}
