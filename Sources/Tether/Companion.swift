import SwiftUI

/// The icon you picked, as someone who lives in the window: it leads you through the tutorial, then moves to the bottom
/// right corner. It only moves when something happened.
@MainActor
final class Companion: ObservableObject {
    static let atHome = "I live here now. I'm in your menu bar too. Press Pause there and I stop looking."
    static let isNew = "Hi, I'm new here. Want a different companion? Go to Settings, then Look."

    /// What it's saying in its corner, for a few seconds.
    @Published private(set) var says: String?
    /// Counts up for each little hop.
    @Published private(set) var hops = 0
    private let store: UserDefaults?
    private var talk: Task<Void, Never>?

    init(store: UserDefaults?) { self.store = store }

    func hop() { hops += 1 }

    /// The tutorial is over. Its first words in the corner wait until you can see them.
    func moveIn(seen: Bool) {
        store?.set(seen ? "met" : "moved", forKey: "companion")
        if seen { say(Self.atHome) }
    }

    /// The window opened, and the tutorial isn't on: words that waited, or a hello to people who had Tether before it had a companion.
    func greet() {
        guard let store, store.string(forKey: "companion") != "met" else { return }
        say(store.string(forKey: "companion") == "moved" ? Self.atHome : Self.isNew)
        store.set("met", forKey: "companion")
    }

    /// After it has landed, for about ten seconds.
    private func say(_ s: String) {
        talk?.cancel()
        talk = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) { says = s }
            AccessibilityNotification.Announcement(s).post()
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { hush() }
        }
    }

    func hush() { talk?.cancel(); withAnimation(.snappy) { says = nil } }

    /// For drawing it (--viewshot).
    func pretend(_ s: String?) { says = s }

    static let big: CGFloat = 96, little: CGFloat = 56, edge: CGFloat = 16
    /// How far things at the bottom right stay out of its way.
    static let room: CGFloat = 88

    /// The top of it during the tutorial, in a window this tall.
    nonisolated static func top(_ height: CGFloat) -> CGFloat { 48 + max(0, min(height, 900) - 640) * 0.35 + max(0, height - 900) / 2 }
}

/// One view above everything in the window, so it moves from the tutorial to its corner and never fades out in between.
struct CompanionView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var companion: Companion
    @ObservedObject private var tutorial: Tutorial
    @ObservedObject private var look = Look.shared
    let height: CGFloat
    @State private var open = false
    @Environment(\.sky) private var sky
    @Environment(\.accessibilityReduceMotion) private var still

    init(model: AppModel, height: CGFloat) { self.model = model; companion = model.companion; tutorial = model.tutorial; self.height = height }

    var body: some View {
        let guiding = tutorial.isOn, size = guiding ? Companion.big : Companion.little
        Button { if !guiding { companion.hush(); open.toggle() } } label: {
            Image(nsImage: look.sticker()).resizable().interpolation(.high).frame(width: size, height: size)
                .shadow(color: .black.opacity(sky.kind == .day ? 0.2 : 0.4), radius: size / 10, y: size / 20)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyframeAnimator(initialValue: 0.0, trigger: still ? 0 : companion.hops) { v, y in v.offset(y: y) } keyframes: { _ in
            CubicKeyframe(-13, duration: 0.16)
            SpringKeyframe(0, duration: 0.4, spring: .bouncy)
        }
        .allowsHitTesting(!guiding)
        .opacity(guiding && tutorial.now.step == .color ? 0 : 1)   // you meet it on the second screen
        .accessibilityHidden(guiding).accessibilityLabel("Your companion").accessibilityHint("Shows what you're working on")
        .help("What am I working on?")
        .popover(isPresented: $open, arrowEdge: .top) { CompanionCard(model: model) { open = false } }
        .overlay(alignment: .bottomTrailing) {
            if let s = companion.says, !guiding { speech(s).fixedSize().offset(y: -size - 8).transition(.opacity) }
        }
        .padding(EdgeInsets(top: guiding ? Companion.top(height) : 0, leading: 0, bottom: guiding ? 0 : Companion.edge, trailing: guiding ? 0 : Companion.edge))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: guiding ? .top : .bottomTrailing)
        .animation(still ? nil : .smooth(duration: 0.9), value: guiding)
        .onChange(of: model.tab) { open = false }
        .onChange(of: guiding) { open = false }
        .onChange(of: model.reminderLog.count) { companion.hop() }
    }

    private func speech(_ s: String) -> some View {
        Button { companion.hush() } label: {
            Text(s).font(.system(size: 15, weight: .medium)).foregroundStyle(sky.ink).multilineTextAlignment(.leading).lineSpacing(2)
                .frame(width: 250, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 13)
                .background(sky.kind == .day ? .white : Color(hex: 0x2f3d68), in: .rect(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(sky.cardEdge))
                .shadow(color: .black.opacity(0.16), radius: 12, y: 5)
        }
        .buttonStyle(.plain).accessibilityHint("Closes this")
    }
}

/// What you're on right now and its one button, when you click the companion.
struct CompanionCard: View {
    @ObservedObject var model: AppModel
    @State private var fixing = false
    @ObservedObject private var skyNow = Sky.shared
    let close: () -> Void

    init(model: AppModel, close: @escaping () -> Void) { self.model = model; self.close = close }

    var body: some View {
        let line = TaskLine(model), sky = skyNow.colors
        VStack(alignment: .leading, spacing: 4) {
            Text(line.small).font(.system(size: 14)).foregroundStyle(sky.soft)
            Text(line.big).font(.system(size: 24, design: .serif)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            if let n = line.note { Text(n).font(.system(size: 14)).foregroundStyle(sky.soft).fixedSize(horizontal: false, vertical: true) }
            Group {
                switch line.fix {
                case .notRight, .none:
                    if fixing { NotRightView(model: model) { close() } } else { Button(line.fix == .none ? "Tell Tether what you're doing" : "Not right?") { fixing = true } }
                case .endBreak: Button("End the break") { model.endBreak(); close() }
                case .start: Button("Start watching") { model.start(); close() }
                case .permission(let id): Button("Turn it on") { SetupSteps.all(model).first { $0.id == id }?.grant(); close() }
                case .wait: EmptyView()
                }
            }
            .buttonStyle(PillButton(small: true)).padding(.top, 8)
        }
        .padding(18).frame(width: 300, alignment: .leading)
        .background(SkyBackground())
        .under(sky)
    }
}
