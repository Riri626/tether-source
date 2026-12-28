import SwiftUI

/// The icons you can pick for Tether. Each is a small drawing in a 100 × 100 box: `{ink}` is its outline,
/// `{color}` your colour and `{light}` a pale shade of it.
enum TetherIcon: String, CaseIterable, Identifiable {
    case logo, cat, strawberry, planet, bow, yarn, flower
    var id: String { rawValue }

    var title: String {
        switch self {
        case .logo: "Tether"
        case .cat: "Cat"
        case .strawberry: "Strawberry"
        case .planet: "Planet"
        case .bow: "Bow"
        case .yarn: "Yarn"
        case .flower: "Flower"
        }
    }

    var drawing: String {
        switch self {
        case .logo: """
            <g transform="translate(17.700 6.300) scale(2.300)"><g fill="{light}"><ellipse cx="9.550" cy="19" rx="8.150" ry="17.600"/><ellipse cx="18.600" cy="19" rx="8.100" ry="17.600"/></g>
            <g fill="none" stroke="{ink}" stroke-width="{thin}" stroke-linecap="round"><path d="M13.700 3.300C12.500 2.100 11 1.400 9.500 1.400C5 1.400 1.400 9.200 1.400 19C1.400 28.800 5 36.600 9.500 36.600C14 36.600 17.700 28.800 17.700 19C17.700 15.100 17.100 11.600 16.200 8.700"/><path d="M12.300 29.900C11.200 26.900 10.500 23.200 10.500 19C10.500 9.200 14.100 1.400 18.600 1.400C23.100 1.400 26.700 9.200 26.700 19C26.700 28.800 23.100 36.600 18.600 36.600C17.200 36.600 15.900 35.900 14.800 34.600"/></g></g>
            """
        case .cat: """
            <path d="M19 17L38 30H63L82 17V53C82 71 68 84 50.500 84C33 84 19 71 19 53Z" fill="{light}" stroke="{ink}" stroke-width="{line}" stroke-linejoin="round"/>
            <path d="M8 57L23 61M93 57L78 61" stroke="{ink}" stroke-width="{line}" stroke-linecap="round"/><circle cx="36.500" cy="51" r="5.500" fill="{ink}"/><circle cx="64.500" cy="51" r="5.500" fill="{ink}"/><path d="M45 60H56L50.500 66.500Z" fill="{ink}" stroke="{ink}" stroke-width="2" stroke-linejoin="round"/>
            """
        case .strawberry: """
            <path d="M50 89C33 81 18 63 18 43C18 31 29 25 40 28C46 30 54 30 60 28C71 25 82 31 82 43C82 63 67 81 50 89Z" fill="{color}" stroke="{ink}" stroke-width="{line}" stroke-linejoin="round"/>
            <path d="M27 25C33 19 39 20 43 23C42 17 45 11 50 8C55 11 58 17 57 23C61 20 67 19 73 25C67 32 57 33 50 30C43 33 33 32 27 25Z" fill="{light}" stroke="{ink}" stroke-width="{line}" stroke-linejoin="round"/>
            <circle cx="38" cy="50" r="5" fill="{ink}"/><circle cx="62" cy="50" r="5" fill="{ink}"/><path d="M42 60Q50 68 58 60" fill="none" stroke="{ink}" stroke-width="{line}" stroke-linecap="round"/>
            """
        case .planet: """
            <g transform="rotate(-32 50 50)"><ellipse cx="50" cy="50" rx="46" ry="12" fill="none" stroke="{color}" stroke-width="{line}"/></g>
            <circle cx="50" cy="50" r="25" fill="{light}" stroke="{ink}" stroke-width="{line}"/>
            <g transform="rotate(-32 50 50)"><path d="M4 50C4 56.600 24.600 62 50 62C75.400 62 96 56.600 96 50" fill="none" stroke="{color}" stroke-width="{line}" stroke-linecap="round"/></g>
            """
        case .bow: """
            <path d="M45 52L28 86M55 52L72 86" stroke="{color}" stroke-width="{line}" stroke-linecap="round"/>
            <path d="M46 41C38 28 17 15 12 26C8 38 13 62 24 62C34 62 43 55 46 49Z" fill="{light}" stroke="{ink}" stroke-width="{line}" stroke-linejoin="round"/><path d="M54 41C62 28 83 15 88 26C92 38 87 62 76 62C66 62 57 55 54 49Z" fill="{light}" stroke="{ink}" stroke-width="{line}" stroke-linejoin="round"/>
            <circle cx="50" cy="45" r="8" fill="{color}" stroke="{ink}" stroke-width="{line}"/>
            """
        case .yarn: """
            <path d="M34 54C35 66 41 72 53 72" fill="none" stroke="{color}" stroke-width="{line}" stroke-linecap="round"/>
            <circle cx="34" cy="32" r="22" fill="{color}" stroke="{ink}" stroke-width="{line}"/><path d="M13 27C28 24 44 32 51 46M25 12C37 22 40 38 33 54M18 47C22 34 36 24 53 23" fill="none" stroke="{ink}" stroke-width="{line}" stroke-linecap="round"/>
            <path d="M52 73L61 60H93V86H61Z" fill="{light}" stroke="{ink}" stroke-width="{line}" stroke-linejoin="round"/>
            """
        case .flower: """
            <g fill="{light}" stroke="{ink}" stroke-width="{line}"><circle cx="50" cy="25" r="16.500"/><circle cx="74" cy="42.500" r="16.500"/><circle cx="65" cy="71" r="16.500"/><circle cx="35" cy="71" r="16.500"/><circle cx="26" cy="42.500" r="16.500"/></g>
            <circle cx="50" cy="51" r="11" fill="{color}" stroke="{ink}" stroke-width="{line}"/>
            """
        }
    }

    /// The drawing's insides, with colours filled in. `line` is how thick the outline is, out of 100.
    func parts(ink: String, color: String, light: String, line: Double) -> String {
        drawing.replacingOccurrences(of: "{ink}", with: ink).replacingOccurrences(of: "{color}", with: color)
            .replacingOccurrences(of: "{light}", with: light).replacingOccurrences(of: "{line}", with: String(line))
            .replacingOccurrences(of: "{thin}", with: String(line / 2.3))
    }
}

/// How you've made Tether look: your icon and your colour. Used by the menu bar icon, the bars, the map and the app icon.
@MainActor
final class Look: ObservableObject {
    static let shared = Look(store: AppModel.isTest ? nil : .standard)
    nonisolated static let ink = "#1c2a44"

    @Published var icon: TetherIcon { didSet { save() } }
    /// Where you are on the wheel: `hue` goes clockwise from red at the top, `strength` from white in the middle to the edge.
    /// Nothing until you've turned it: then Tether has its own colours.
    @Published var hue: Double? { didSet { save() } }
    @Published var strength: Double { didSet { save() } }
    /// The app's own icon shows your companion too. Otherwise it stays Tether's logo, in your colour.
    @Published var asAppIcon: Bool { didSet { save() } }
    /// Whether the window should show the screen for picking them.
    @Published var picking = false
    private var iconTask: Task<Void, Never>?
    private let store: UserDefaults?

    init(store: UserDefaults? = .standard) {
        self.store = store
        icon = store?.string(forKey: "lookIcon").flatMap(TetherIcon.init) ?? .logo
        hue = store?.object(forKey: "lookHue") as? Double
        // Before there was a choice, the app icon always followed the companion: whoever had one keeps it.
        asAppIcon = store?.object(forKey: "lookAsAppIcon") as? Bool ?? (store?.string(forKey: "lookIcon").map { $0 != TetherIcon.logo.rawValue } ?? false)
        strength = store?.object(forKey: "lookStrength") as? Double ?? 0.65
    }

    var isMine: Bool { hue != nil || icon != .logo }
    /// What the app icon shows.
    var appFace: TetherIcon { asAppIcon ? icon : .logo }
    var isAppIconMine: Bool { hue != nil || appFace != .logo }
    var seenPicker: Bool { get { store?.bool(forKey: "lookSeen") ?? true } set { store?.set(newValue, forKey: "lookSeen") } }

    private func save() {
        guard let store else { return }
        store.set(icon.rawValue, forKey: "lookIcon"); store.set(strength, forKey: "lookStrength"); store.set(asAppIcon, forKey: "lookAsAppIcon")
        if let hue { store.set(hue, forKey: "lookHue") } else { store.removeObject(forKey: "lookHue") }
        // The app's own icon waits until you've stopped turning the wheel.
        iconTask?.cancel()
        iconTask = Task { try? await Task.sleep(for: .seconds(0.8)); if !Task.isCancelled { self.applyAppIcon() } }
    }

    func reset() { icon = .logo; hue = nil; strength = 0.65; asAppIcon = false }

    /// Colours to start from, on the tutorial's first screen. The first is Tether's own.
    static let presets: [(name: String, hue: Double?, strength: Double)] = [("Sky", nil, 0.65), ("Lavender", 0.73, 0.55), ("Rose", 0.95, 0.55), ("Peach", 0.06, 0.6), ("Honey", 0.12, 0.6), ("Mint", 0.42, 0.5), ("Ocean", 0.53, 0.75)]

    // MARK: Colours

    /// Tether's own sky blue, until you pick.
    private var tone: (h: Double, s: Double, b: Double) { hue.map { ($0, strength * 0.72, 0.93) } ?? (0.604, 0.32, 0.9) }
    var color: Color { let t = tone; return Color(hue: t.h, saturation: t.s, brightness: t.b) }
    private func hex(_ s: Double, _ b: Double) -> String {
        let c = NSColor(hue: tone.h, saturation: s, brightness: b, alpha: 1).usingColorSpace(.sRGB) ?? .white
        return String(format: "#%02x%02x%02x", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }
    var colorHex: String { hex(tone.s, tone.b) }
    var lightHex: String { hex(tone.s * 0.32, 0.985) }

    /// A shade of your colour for the `i`th kind of thing on the map, from pale to deep. Nothing until you've picked one.
    func shade(_ i: Int, of n: Int) -> Color? {
        guard hue != nil else { return nil }
        let k = Double(i) / Double(max(1, n - 1)), t = tone
        return Color(hue: t.h, saturation: min(1, t.s * (0.45 + k * 1.05)), brightness: 0.98 - k * 0.42)
    }

    // MARK: Pictures

    /// Your icon. `plain` leaves its insides see-through, for the menu bar before you've picked a colour.
    func picture(_ which: TetherIcon? = nil, size: CGFloat, ink: String = Look.ink, line: Double = 5, plain: Bool = false) -> NSImage {
        let body = (which ?? icon).parts(ink: ink, color: colorHex, light: plain ? "none" : lightHex, line: line)
        return Self.image("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"100\" viewBox=\"0 0 100 100\">\(body)</svg>", size: size)
    }

    /// Your icon with a white edge, like a sticker, so it stands out on any sky. Made once for each icon and colour.
    func sticker() -> NSImage {
        let key = icon.rawValue + colorHex
        if let made, made.key == key { return made.image }
        let edge = icon.parts(ink: "#ffffff", color: "#ffffff", light: "#ffffff", line: 15), body = icon.parts(ink: Self.ink, color: colorHex, light: lightHex, line: 5)
        let i = Self.image("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"116\" height=\"116\" viewBox=\"-8 -8 116 116\">\(edge)\(body)</svg>", size: Companion.big)
        made = (key, i)
        return i
    }
    private var made: (key: String, image: NSImage)?

    private static func image(_ svg: String, size: CGFloat) -> NSImage {
        let i = NSImage(data: Data(svg.utf8)) ?? NSImage(); i.size = NSSize(width: size, height: size); return i
    }

    /// The menu bar icon, with a small dot on it: orange when you're off task, blue when there's a new version.
    func menuBar(dark: Bool, offTask: Bool, update: Bool = false) -> NSImage {
        let ink = dark ? "#ffffff" : "#1d1d1f", side: CGFloat = 19
        // On a dark menu bar an icon with a pale inside needs dark features, so there the outline takes your colour's pale shade.
        let art = icon == .logo && hue == nil ? picture(size: side, ink: ink, line: 6.5, plain: true)
            : icon == .logo ? picture(size: side, ink: dark ? lightHex : ink, line: 6.5, plain: dark)
            : picture(size: side, ink: dark ? "#141a2a" : ink, line: 6)
        let out = NSImage(size: NSSize(width: side, height: side))
        out.lockFocus()
        if dark && icon != .logo {
            // A pale edge so the outline shows against the dark bar.
            let halo = picture(size: side, ink: "#ffffff", line: 13); halo.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        }
        art.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        if offTask || update {
            let r = NSRect(x: side - 7.5, y: side - 7.5, width: 7, height: 7)
            NSGraphicsContext.current?.compositingOperation = .clear; NSBezierPath(ovalIn: r.insetBy(dx: -1.2, dy: -1.2)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver; (offTask ? NSColor.systemOrange : .systemBlue).setFill(); NSBezierPath(ovalIn: r).fill()
        }
        out.unlockFocus()
        out.accessibilityDescription = offTask ? "Tether, off task" : update ? "Tether, new version ready" : "Tether"
        return out
    }

    /// The small round sign in the corner of a bar's icon. A picture, because glass turns plain colours white.
    static func badge(_ symbol: String, on color: NSColor, ink: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 17, height: 17), flipped: false) { r in
            NSColor.white.setFill(); NSBezierPath(ovalIn: r).fill()
            color.setFill(); NSBezierPath(ovalIn: r.insetBy(dx: 1.2, dy: 1.2)).fill()
            let set = NSImage.SymbolConfiguration(pointSize: 8, weight: .bold).applying(.init(paletteColors: [ink]))
            if let s = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(set) {
                s.draw(in: NSRect(x: r.midX - s.size.width / 2, y: r.midY - s.size.height / 2, width: s.size.width, height: s.size.height))
            }
            return true
        }
    }

    /// The app icon: your icon in front of a sky. Before you pick, the same picture as Tether.icns.
    func appIcon(size: CGFloat) -> NSImage {
        let mine = hue != nil, sky = mine ? [hex(min(1, tone.s * 1.05), 0.92), hex(tone.s * 0.42, 0.97), "#fddecc"] : ["#9db8e6", "#c7def5", "#fddecc"]
        let face = appFace
        let art = face == .logo ? face.parts(ink: "#ffffff", color: "#ffffff", light: "#ffffff\" fill-opacity=\".22", line: 5) : face.parts(ink: Self.ink, color: colorHex, light: "#ffffff", line: 5)
        let k = face == .logo ? 6.0 : 5.2, off = 512 - 50 * k
        return Self.image("""
            <svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024"><defs><linearGradient id="s" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="\(sky[0])"/><stop offset=".55" stop-color="\(sky[1])"/><stop offset="1" stop-color="\(sky[2])"/></linearGradient></defs>
            <rect x="100" y="100" width="824" height="824" rx="186" fill="url(#s)"/><rect x="104" y="104" width="816" height="816" rx="182" fill="none" stroke="#ffffff" stroke-opacity=".55" stroke-width="8"/><g transform="translate(\(off) \(off)) scale(\(k))">\(art)</g></svg>
            """, size: size)
    }

    /// Gives the app in Finder, Spotlight and alerts your icon, or its own one back.
    func applyAppIcon() {
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return }
        NSApp.applicationIconImage = isAppIconMine ? appIcon(size: 512) : nil
        let key = isAppIconMine ? "\(appFace.rawValue) \(colorHex)" : "", path = Bundle.main.bundlePath, has = FileManager.default.fileExists(atPath: path + "/Icon\r")
        // An update puts Tether's own icon back, so look at what's there and not only at what was last set.
        guard key != (store?.string(forKey: "lookAppIcon") ?? "") || has != isAppIconMine else { return }
        if NSWorkspace.shared.setIcon(isAppIconMine ? appIcon(size: 512) : nil, forFile: path) { store?.set(key, forKey: "lookAppIcon") }
        else { Log.info("[look] couldn't change the app's icon") }
    }
}

// MARK: - Picking them

/// "Make yourself at home": the wheel and the icons. The last step of setup, and behind a button in the menu.
struct LookView: View {
    @ObservedObject var look: Look
    /// Without its own sky, inside the tutorial.
    var bare = false
    var onDone: () -> Void
    @Environment(\.sky) private var sky

    private let day = Color(red: 0.11, green: 0.165, blue: 0.267)

    private var ink: Color { bare ? sky.ink : day }

    var body: some View {
        HStack(spacing: 36) {
            VStack(alignment: .leading, spacing: 10) {
                Image(nsImage: look.appIcon(size: 170)).accessibilityLabel("How the app icon will look")
                    .padding(.leading, -14)
                Text("Make yourself at home.").font(.system(size: 46, design: .serif)).lineSpacing(-4).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text("Your icons, your colors.").font(.system(size: 18, design: .rounded))
                Text("Pick from the icon library, then turn the wheel until it matches your Mac.")
                    .font(.system(size: 14)).fixedSize(horizontal: false, vertical: true)
                Toggle("Make my companion the app icon", isOn: $look.asAppIcon).toggleStyle(.checkbox).tint(sky.accent).font(.system(size: 14, weight: .medium)).padding(.top, 6)
                HStack(spacing: 10) {
                    Button("Done") { onDone() }.buttonStyle(PillButton(main: true)).keyboardShortcut(.defaultAction)
                    Button("Start over") { withAnimation(.snappy) { look.reset() } }.buttonStyle(PillButton()).disabled(!look.isMine)
                }
                .controlSize(.large).padding(.top, 14)
            }
            .frame(width: 290, alignment: .leading)
            VStack(spacing: 40) {
                ColorWheel(look: look).frame(width: 230, height: 230)
                HStack(spacing: 10) {
                    ForEach(TetherIcon.allCases) { i in
                        Button { withAnimation(.snappy) { look.icon = i } } label: {
                            Image(nsImage: look.picture(i, size: 44))
                                .frame(width: 64, height: 64)
                                .background(.white.opacity(0.86), in: .rect(cornerRadius: 17))
                                .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(look.icon == i ? ink : .clear, lineWidth: 2.5))
                                .contentShape(.rect(cornerRadius: 17))
                        }
                        .buttonStyle(.plain).help(i.title).accessibilityLabel(i.title).accessibilityAddTraits(look.icon == i ? .isSelected : [])
                    }
                }
                .padding(11)
                .background(.white.opacity(0.34), in: .rect(cornerRadius: 27))
                .overlay(RoundedRectangle(cornerRadius: 27).strokeBorder(.white.opacity(0.8)))
            }
            .frame(maxWidth: .infinity)
        }
        .padding(44)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(ink)
        .background { if !bare { LinearGradient(stops: [.init(color: Color(red: 0.561, green: 0.749, blue: 0.898), location: 0), .init(color: Color(red: 0.757, green: 0.855, blue: 0.922), location: 0.5), .init(color: Color(red: 0.89, green: 0.875, blue: 0.86), location: 0.78), .init(color: Color(red: 0.933, green: 0.867, blue: 0.808), location: 1)], startPoint: .top, endPoint: .bottom).ignoresSafeArea() } }
        .environment(\.colorScheme, bare ? sky.scheme : .light)
    }
}

/// Every colour in a circle: drag the knob, or use the arrow keys.
struct ColorWheel: View {
    @ObservedObject var look: Look
    @FocusState private var focused: Bool
    /// The design's soft colours, from red at the top.
    private static let rim = [(242, 140, 136), (242, 178, 114), (214, 212, 132), (150, 210, 154), (124, 192, 220), (143, 156, 236), (196, 154, 230), (240, 136, 184), (242, 140, 136)]
        .map { Color(red: $0.0 / 255, green: $0.1 / 255, blue: $0.2 / 255) }

    var body: some View {
        GeometryReader { g in
            let r = min(g.size.width, g.size.height) / 2, mid = CGPoint(x: g.size.width / 2, y: g.size.height / 2)
            let a = (look.hue ?? 0.604) * 2 * .pi, d = (look.hue == nil ? 0.45 : look.strength) * (r - 20)
            ZStack {
                Circle().fill(AngularGradient(colors: Self.rim, center: .center, angle: .degrees(-90)))
                    .overlay(Circle().fill(RadialGradient(colors: [.white, .white.opacity(0.75), .white.opacity(0)], center: .center, startRadius: r * 0.06, endRadius: r * 0.92)))
                    .overlay(Circle().strokeBorder(.white.opacity(focused ? 1 : 0.72), lineWidth: focused ? 9 : 7))
                    .shadow(color: Color(red: 0.2, green: 0.25, blue: 0.45).opacity(0.28), radius: 18, y: 12)
                Circle().fill(look.color).frame(width: 38, height: 38)
                    .overlay(Circle().strokeBorder(.white, lineWidth: 5).padding(-4))
                    .shadow(color: .black.opacity(0.22), radius: 6, y: 3)
                    .position(x: mid.x + sin(a) * d, y: mid.y - cos(a) * d)
            }
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let x = v.location.x - mid.x, y = v.location.y - mid.y
                let turn = atan2(x, -y) / (2 * .pi)
                look.strength = min(1, max(0.12, (x * x + y * y).squareRoot() / (r - 20))); look.hue = turn < 0 ? turn + 1 : turn
            })
        }
        .focusable().focusEffectDisabled().focused($focused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { k in
            switch k.key {
            case .leftArrow: turn(-1)
            case .rightArrow: turn(1)
            case .upArrow: look.strength = min(1, look.strength + 0.05); turn(0)
            default: look.strength = max(0.12, look.strength - 0.05); turn(0)
            }
            return .handled
        }
        .accessibilityElement().accessibilityLabel("Color wheel").accessibilityValue(look.hue.map { "\(Int($0 * 360)) degrees" } ?? "Tether's own colors")
        .accessibilityAdjustableAction { turn($0 == .increment ? 1 : -1) }
    }

    private func turn(_ n: Double) { let h = (look.hue ?? 0.604) + n / 36; look.hue = h - h.rounded(.down) }
}

/// Follows whether the menu bar is light or dark, which depends on your wallpaper and not only on dark mode.
@MainActor
final class MenuBarTone: ObservableObject {
    @Published var dark = NSApp?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    private var watch: NSKeyValueObservation?

    func start() {
        guard watch == nil else { return }
        Task {
            for _ in 0..<40 {
                if let button = NSApp.windows.lazy.filter({ $0.className.contains("StatusBar") }).compactMap({ $0.contentView }).first {
                    watch = button.observe(\.effectiveAppearance, options: [.initial, .new]) { [weak self] v, _ in
                        MainActor.assumeIsolated { let d = v.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua; if self?.dark != d { self?.dark = d } }
                    }
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }
}
