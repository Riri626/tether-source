import Combine
import SwiftUI

extension Color {
    init(hex: UInt32, _ opacity: Double = 1) {
        self.init(.sRGB, red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255, opacity: opacity)
    }
}

/// The colours a screen is drawn in: by day, by night, or on the glass bar.
struct SkyColors: Equatable {
    enum Kind { case day, night, glass }
    let kind: Kind
    let sky: [Color]
    let ink, soft, card, cardEdge, pill, pillEdge, main, mainInk, accent: Color

    static let day = SkyColors(kind: .day, sky: [0x9cb7e3, 0xd0d7eb, 0xeddadb, 0xfbd6ca].map { Color(hex: $0) }, ink: Color(hex: 0x1c2a44), soft: Color(hex: 0x3b4968),
                               card: .white.opacity(0.55), cardEdge: .white.opacity(0.9), pill: .white.opacity(0.8), pillEdge: .white,
                               main: Color(hex: 0x24324f), mainInk: .white, accent: Color(hex: 0x7b5fb5))
    static let night = SkyColors(kind: .night, sky: [0x17264d, 0x223460, 0x33416f, 0x4a4b78].map { Color(hex: $0) }, ink: Color(hex: 0xf6f8ff), soft: Color(hex: 0xc3cdea),
                                 card: Color(hex: 0xbeceff, 0.13), cardEdge: Color(hex: 0xdce6ff, 0.3), pill: Color(hex: 0xbeceff, 0.2), pillEdge: Color(hex: 0xdce6ff, 0.35),
                                 main: Color(hex: 0xf6f8ff), mainInk: Color(hex: 0x1c2a44), accent: Color(hex: 0xb9a5ee))
    /// The bar stays clear glass. Only its main button and its small signs take your colour.
    @MainActor static var glass: SkyColors {
        let h = Look.shared.hue, s = Look.shared.strength
        return SkyColors(kind: .glass, sky: [], ink: .white, soft: .white.opacity(0.8), card: .black.opacity(0.18), cardEdge: .white.opacity(0.22), pill: .white.opacity(0.2),
                         pillEdge: .white.opacity(0.35), main: h.map { Color(hue: $0, saturation: s * 0.24, brightness: 0.99).opacity(0.95) } ?? .white.opacity(0.95),
                         mainInk: h.map { Color(hue: $0, saturation: 0.58, brightness: 0.27) } ?? Color(hex: 0x1c2a44), accent: h.map { Color(hue: $0, saturation: 0.25, brightness: 1) } ?? Color(hex: 0xd3c4ff))
    }

    /// The same sky, turned to the colour you picked. Its words stay easy to read on every colour (the tests measure it).
    static func tinted(_ h: Double, _ strength: Double, night: Bool) -> SkyColors {
        func c(_ turn: Double, _ s: Double, _ b: Double) -> Color { let x = h + turn; return Color(hue: x - x.rounded(.down), saturation: min(1, s), brightness: b) }
        let k = 0.35 + strength, n = min(1, k)
        return night
            ? SkyColors(kind: .night, sky: [c(0, 0.68 * n, 0.29), c(0, 0.62 * n, 0.36), c(0.02, 0.55 * n, 0.38), c(0.05, 0.5 * n, 0.41)], ink: Color(hex: 0xf6f8ff), soft: c(0, 0.09, 0.97),
                        card: .white.opacity(0.13), cardEdge: .white.opacity(0.3), pill: .white.opacity(0.2), pillEdge: .white.opacity(0.35), main: Color(hex: 0xf6f8ff), mainInk: c(0, 0.58, 0.27), accent: c(0, 0.3, 0.95))
            : SkyColors(kind: .day, sky: [c(0, 0.27 * k, 0.92), c(0, 0.14 * k, 0.94), c(0.04, 0.1 * k, 0.95), c(0.08, 0.2 * k, 0.985)], ink: c(0, 0.58, 0.27), soft: c(0, 0.5, 0.32),
                        card: .white.opacity(0.55), cardEdge: .white.opacity(0.9), pill: .white.opacity(0.8), pillEdge: .white, main: c(0, 0.55, 0.31), mainInk: .white, accent: c(0, 0.6, 0.55))
    }

    var scheme: ColorScheme { kind == .day ? .light : .dark }

    /// The colour of the `i`th thing in “Your day”: shades of yours once you've picked one.
    @MainActor func lane(_ i: Int, rest: Bool) -> Color {
        if rest { return Color(hex: 0xb98fa6) }
        return (kind == .day ? Look.shared.shade(i + 2, of: 6) : Look.shared.shade(i, of: 4)) ?? Color(hex: [0x8f7bd0, 0x6f98dc, 0x6fb6a6, 0xe08aa0][i % 4])
    }
}

extension EnvironmentValues { @Entry var sky = SkyColors.day }

/// Day or night, from the clock or as you picked in Settings.
@MainActor
final class Sky: ObservableObject {
    enum Mode: String, CaseIterable {
        case follow, day, night
        var title: String { switch self { case .follow: "Follow the time"; case .day: "Day"; case .night: "Night" } }
    }

    static let shared = Sky(store: AppModel.isTest ? nil : .standard)
    @Published var mode: Mode { didSet { store?.set(mode.rawValue, forKey: "sky"); look() } }
    @Published private(set) var isNight = false
    private let store: UserDefaults?
    private var timer: Timer?
    private var picked: AnyCancellable?

    init(store: UserDefaults? = .standard) {
        self.store = store
        mode = store?.string(forKey: "sky").flatMap(Mode.init) ?? .follow
        look()
        // Everything that follows the sky follows your colour too.
        picked = Look.shared.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
    }

    var colors: SkyColors { Look.shared.hue.map { .tinted($0, Look.shared.strength, night: isNight) } ?? (isNight ? .night : .day) }

    private func look() {
        let n = switch mode { case .follow: Self.isNight(Date()); case .day: false; case .night: true }
        if n != isNight { isNight = n }
    }

    /// When the sun is up, guessed from the date and the time zone. The same guess as the website's.
    nonisolated static func sun(_ now: Date, zone: TimeZone = .current) -> (rise: Double, set: Double) {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = zone
        let south = zone.identifier.range(of: #"^(Australia|Antarctica)|Auckland|Johannesburg|Sao_Paulo|Buenos_Aires|Santiago|Montevideo|Asuncion"#, options: .regularExpression) != nil
        let day = Double(cal.ordinality(of: .day, in: .year, for: now) ?? 80)
        let tilt = -0.4093 * cos(2 * .pi * (day + 10) / 365), lat = south ? -0.58 : 0.68
        let half = acos(max(-1, min(1, -tan(lat) * tan(tilt)))) * 12 / .pi + 0.1
        let noon = 12.1 + (zone.isDaylightSavingTime(for: now) ? 1 : 0)
        return (noon - half, noon + half)
    }

    nonisolated static func isNight(_ now: Date, zone: TimeZone = .current) -> Bool {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = zone
        let p = cal.dateComponents([.hour, .minute], from: now), h = Double(p.hour ?? 12) + Double(p.minute ?? 0) / 60, s = sun(now, zone: zone)
        return h < s.rise - 0.5 || h > s.set + 0.5
    }
}

// MARK: - Pieces every screen is made of

struct SkyBackground: View {
    @Environment(\.sky) private var sky
    var body: some View { LinearGradient(colors: sky.sky, startPoint: .top, endPoint: .bottom).ignoresSafeArea() }
}

struct SkyCard: ViewModifier {
    @Environment(\.sky) private var sky
    var padding: CGFloat = 20
    func body(content: Content) -> some View {
        content.padding(padding)
            .background(sky.card, in: .rect(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(sky.cardEdge))
    }
}

/// Every button in the new look: a pill, dark for the main one.
struct PillButton: ButtonStyle {
    var main = false
    var small = false
    @Environment(\.sky) private var sky
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: small ? 12.5 : 14, weight: .semibold)).lineLimit(1)
            .foregroundStyle(main ? sky.mainInk : sky.ink)
            .padding(.horizontal, small ? 12 : 18).frame(height: small ? 28 : 38)
            .background(main ? sky.main : sky.pill, in: Capsule(style: .circular))
            .overlay(Capsule(style: .circular).strokeBorder(main ? .clear : sky.pillEdge))
            .contentShape(Capsule(style: .circular))
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.7 : 1)
    }
}

/// The keys to press, drawn as keys.
struct KeyCaps: View {
    var keys = HotKey.words.map(String.init)
    var big = false
    @Environment(\.sky) private var sky
    var body: some View {
        HStack(spacing: big ? 9 : 4) {
            ForEach(Array(keys.enumerated()), id: \.offset) { _, k in
                Text(k).font(.system(size: big ? 24 : 12, weight: .semibold)).foregroundStyle(sky.ink)
                    .frame(width: big ? 58 : 23, height: big ? 58 : 23)
                    .background(sky.pill, in: .rect(cornerRadius: big ? 14 : 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: big ? 14 : 6, style: .continuous).strokeBorder(sky.pillEdge))
                    .padding(.bottom, big ? 24 : 0)
                    .overlay(alignment: .bottom) { if big { Text(["⌃": "Control", "⌥": "Option"][k] ?? "").font(.system(size: 15)).foregroundStyle(sky.soft).fixedSize() } }
            }
        }
        .accessibilityElement().accessibilityLabel("Control Option T")
    }
}

extension View {
    func skyCard(_ padding: CGFloat = 20) -> some View { modifier(SkyCard(padding: padding)) }
    /// Draws everything inside in these colours, system controls too.
    func under(_ c: SkyColors) -> some View { foregroundStyle(c.ink).environment(\.sky, c).environment(\.colorScheme, c.scheme) }
}

extension String {
    /// "your document" at the start of a line.
    var asTitle: String { prefix(1).uppercased() + dropFirst() }
}
