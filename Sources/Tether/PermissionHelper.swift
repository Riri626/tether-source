import AppKit
import ApplicationServices
import Contacts
import EventKit
import SwiftUI

/// Everything Tether asks macOS for, and where in System Settings it's turned on.
enum PermissionNeed: String, CaseIterable {
    case ax, screen, reminders, contacts, disk, ai

    var title: String {
        switch self {
        case .ax: "Accessibility"
        case .screen: "Screen Recording"
        case .reminders: "Reminders"
        case .contacts: "Contacts"
        case .disk: "Full Disk Access"
        case .ai: "Apple Intelligence"
        }
    }

    /// The name of its list in Privacy & Security.
    var anchor: String? {
        switch self {
        case .ax: "Privacy_Accessibility"
        case .screen: "Privacy_ScreenCapture"
        case .reminders: "Privacy_Reminders"
        case .contacts: "Privacy_Contacts"
        case .disk: "Privacy_AllFiles"
        case .ai: nil
        }
    }

    /// Addresses to try, best first. The last one is System Settings itself, so something always opens.
    var addresses: [URL] { Self.addresses(anchor) }
    static func addresses(_ anchor: String?) -> [URL] {
        // The first form is the one macOS 27 uses in its own pop-ups; the second names the page directly.
        let pages = anchor.map { ["com.apple.preference.security?" + $0, "com.apple.settings.PrivacySecurity.extension?" + $0] } ?? ["com.apple.Siri-Settings.extension"]
        return pages.compactMap { URL(string: "x-apple.systempreferences:" + $0) } + [URL(fileURLWithPath: "/System/Applications/System Settings.app")]
    }

    /// Lists you can drop an app into.
    var canDrag: Bool { [.ax, .screen, .disk].contains(self) }
    /// Often only starts working after Tether reopens.
    var mayNeedReopen: Bool { [.screen, .disk].contains(self) }

    /// What to do in System Settings. Said here once, for the panel, Settings and the tutorial.
    var after: String {
        switch self {
        case .screen: "Switch on Tether in the list. If your Mac offers Quit & Reopen, press it."
        case .ai: "Switch on Apple Intelligence, then come back."
        default: "Find Tether in the list and switch it on. Your Mac may ask for your password."
        }
    }

    /// Still off a while later, often because the list has an older copy of Tether.
    var help: String {
        if self == .ai { return "Already on? Your Mac may still be getting it ready." }
        return (mayNeedReopen ? "Already on? Reopen Tether. Still off after that? Pick Tether in the list, press −, then press Turn on here again." : canDrag ? "Already on? Pick Tether in the list, press −, then press Turn on here again." : "Already on? Turn it off and on again.") + " Greyed out? Your school or work blocks it."
    }

    func isOn(_ p: AppModel.Permissions) -> Bool {
        switch self {
        case .ax: p.accessibility
        case .screen: p.screen
        case .reminders: p.reminders
        case .contacts: p.contacts
        case .disk: p.fullDisk
        case .ai: p.model || Self.isDownloading(p.modelStatus)
        }
    }

    static func isDownloading(_ status: String) -> Bool { status.contains("downloading") }
    /// Why Apple Intelligence isn't there, if it's something else than a switch.
    static func aiTrouble(_ p: AppModel.Permissions) -> String? {
        if p.model || p.modelStatus.isEmpty || p.modelStatus.hasPrefix("Turn on") { return nil }
        return isDownloading(p.modelStatus) ? "It's on. Your Mac is still downloading it." : p.modelStatus + "."
    }

    /// What pressing "Turn on" does.
    enum Press: Equatable {
        /// Already on: just say so.
        case sayOn
        /// Only macOS's own pop-up, which has the button to allow it.
        case popup
        /// Ask macOS, which puts Tether in the list. If that shows a pop-up, Settings waits until it's gone.
        case popupThenSettings
        case settings
    }

    /// `undecided`: macOS hasn't asked about this one yet (only known for Reminders and Contacts).
    func press(on: Bool, undecided: Bool) -> Press {
        if on { return .sayOn }
        switch self {
        case .ax, .screen: return .popupThenSettings
        case .reminders, .contacts: return undecided ? .popup : .settings
        case .disk, .ai: return .settings
        }
    }

    /// After that pop-up: still undecided means it never showed, so Settings it is. A "Don't Allow" is left alone until the next press.
    static func settingsAfterPopup(granted: Bool, undecided: Bool) -> Bool { !granted && undecided }
}

/// What the little panel shows, second by second.
struct HelperState: Equatable {
    enum Face: Equatable { case find, stuck, on, gone(home: Bool) }
    private(set) var face = Face.find
    let start: Date
    private var onSince: Date?
    private var sawSettings = false

    init(start: Date) { self.start = start }

    mutating func tick(_ now: Date, on: Bool, settingsOpen: Bool) {
        if case .gone = face { return }
        if on || onSince != nil {
            let since = onSince ?? now
            onSince = since
            face = now.timeIntervalSince(since) >= 2 ? .gone(home: true) : .on
            return
        }
        let shown = now.timeIntervalSince(start)
        if settingsOpen { sawSettings = true }
        // Closed again, never opened, or forgotten.
        if !settingsOpen, sawSettings || shown >= 15 { face = .gone(home: false) } else if shown >= 600 { face = .gone(home: false) } else { face = shown >= 20 ? .stuck : .find }
    }
}

/// Leads you to the switch: opens the right page of System Settings and stays next to it until the switch is on.
@MainActor
final class PermissionHelper: ObservableObject {
    static let shared = PermissionHelper()
    weak var model: AppModel?
    @Published private(set) var need = PermissionNeed.ax
    @Published private(set) var state = HelperState(start: Date())
    /// What's wrong with Apple Intelligence, if it isn't just the switch.
    @Published private(set) var trouble: String?
    private var panel: NSPanel?
    private var timer: Timer?
    private var job: Task<Void, Never>?
    private var late: Task<Void, Never>?
    /// Its page has been opened. Kept over a reopen.
    @Published private(set) var asked: Set<PermissionNeed> = [] { didSet { store?.set(asked.map(\.rawValue).sorted(), forKey: "permissionsAsked") } }
    /// Still off 20 seconds after that, or after a reopen: time for `help`, and for the full request again.
    @Published private(set) var needsHelp: Set<PermissionNeed> = []
    private let store: UserDefaults? = AppModel.isTest ? nil : .standard
    /// macOS puts up its pop-up only once, so after that there's less to wait for.
    private var prompted: Set<PermissionNeed> = []

    /// At launch, once it's known what's on.
    func start(_ m: AppModel) {
        model = m
        asked = Set((store?.stringArray(forKey: "permissionsAsked") ?? []).compactMap(PermissionNeed.init)).filter { !$0.isOn(m.permissions) }
        needsHelp = asked
    }

    /// The words and the button for one permission that's off.
    func offer(_ need: PermissionNeed, why: String) -> (words: String, button: String) {
        // Not a switch: the Mac can't run it, or is still downloading it.
        if need == .ai, let p = model?.permissions, let t = PermissionNeed.aiTrouble(p) { return (t, p.cantThink ? "" : "Show the list again") }
        return needsHelp.contains(need) ? (need.help, "Turn on") : asked.contains(need) ? (need.after, "Show the list again") : (why, "Turn on")
    }

    /// That button: the list again, or the whole request.
    func press(_ need: PermissionNeed) { if asked.contains(need), !needsHelp.contains(need) { openSettings(need) } else { turnOn(need) } }

    /// "Turn on" was pressed. Always ends somewhere you can see.
    func turnOn(_ need: PermissionNeed) {
        guard !AppModel.isTest, let model else { return }
        job?.cancel()
        hide()
        needsHelp.remove(need)
        model.refreshPermissions()
        switch need.press(on: need.isOn(model.permissions), undecided: undecided(need)) {
        case .sayOn: show(need)
        case .settings: openSettings(need)
        case .popup:
            job = Task {
                let granted = need == .reminders ? await model.reminders.requestReminderAccess() : await model.reminders.contacts.requestAccess()
                model.refreshPermissions()
                if !granted { asked.insert(need) }
                if !Task.isCancelled, PermissionNeed.settingsAfterPopup(granted: granted, undecided: undecided(need)) { openSettings(need) }
            }
        case .popupThenSettings:
            if need == .ax { _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) } else { _ = CGRequestScreenCaptureAccess() }
            let first = prompted.insert(need).inserted
            job = Task {
                await popupGone(within: first ? 1.2 : 0.3)
                if !Task.isCancelled { openSettings(need) }
            }
        }
    }

    private func undecided(_ need: PermissionNeed) -> Bool {
        switch need {
        case .reminders: EKEventStore.authorizationStatus(for: .reminder) == .notDetermined
        case .contacts: CNContactStore.authorizationStatus(for: .contacts) == .notDetermined
        default: false
        }
    }

    /// Waits a moment for macOS's pop-up, and if there is one until you've answered it.
    private func popupGone(within seconds: Double) async {
        var waited = 0.0
        while !Self.popupIsUp(), waited < seconds, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(150)); waited += 0.15 }
        while Self.popupIsUp(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(300)) }
    }

    private static func windows(_ option: CGWindowListOption) -> [(pid: pid_t, frame: CGRect, layer: Int)] {
        (CGWindowListCopyWindowInfo([option, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []).compactMap { w in
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, let b = w[kCGWindowBounds as String] as? NSDictionary, let f = CGRect(dictionaryRepresentation: b) else { return nil }
            return (pid, f, w[kCGWindowLayer as String] as? Int ?? 0)
        }
    }

    private static func popupIsUp() -> Bool {
        let asking = Set(NSWorkspace.shared.runningApplications.filter { ["com.apple.UserNotificationCenter", "com.apple.accessibility.universalAccessAuthWarn"].contains($0.bundleIdentifier) }.map(\.processIdentifier))
        return !asking.isEmpty && windows(.optionOnScreenOnly).contains { asking.contains($0.pid) && $0.frame.height > 60 }
    }

    func openSettings(_ need: PermissionNeed) {
        guard Self.open(need.addresses) else { return }
        asked.insert(need)
        show(need)
        late?.cancel()
        late = Task {
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled, let model, !need.isOn(model.permissions) { needsHelp.insert(need) }
        }
    }

    /// Opens the first address that works.
    @discardableResult static func open(_ addresses: [URL], with opener: ((URL) -> Bool)? = nil) -> Bool {
        if opener == nil, AppModel.isTest { return false }
        let opener = opener ?? { NSWorkspace.shared.open($0) }
        return addresses.contains { opener($0) }
    }

    // MARK: The panel

    private static var settings: NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first }

    private func show(_ need: PermissionNeed) {
        hide()
        pretend(need, HelperState(start: Date()))
        let host = NSHostingView(rootView: PermissionPanelView(helper: self).onGeometryChange(for: CGSize.self, of: \.size) { [weak self] in self?.place($0) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top))
        host.sizingOptions = []
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: NSHostingView(rootView: PermissionPanelView(helper: self)).fittingSize), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        TopStack.dress(p)
        p.contentView = host
        panel = p
        tick()
        guard panel != nil else { return }
        p.orderFrontRegardless()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
    }

    private func tick() {
        guard let model else { return hide() }
        model.refreshPermissions()
        let t = PermissionNeed.aiTrouble(model.permissions)
        if need == .ai, trouble != t { trouble = t }
        if need.isOn(model.permissions), asked.contains(need) { asked.remove(need); needsHelp.remove(need) }
        var next = state
        next.tick(Date(), on: need.isOn(model.permissions), settingsOpen: Self.settings != nil)
        if case .gone(let home) = next.face { hide(); if home { AppDelegate.openHome?() }; return }
        if next != state { state = next }
        if NSEvent.pressedMouseButtons == 0 { place(panel?.frame.size ?? .zero) }
    }

    private func place(_ size: CGSize) {
        guard let p = panel, size.height > 10 else { return }
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let window = Self.settings.flatMap { s in Self.windows(.optionOnScreenOnly).filter { $0.pid == s.processIdentifier && $0.layer == 0 && $0.frame.height > 200 }.map(\.frame).max { $0.height < $1.height } }
            .map { NSRect(x: $0.minX, y: top - $0.maxY, width: $0.width, height: $0.height) }
        let screen = window.flatMap { w in NSScreen.screens.first { $0.frame.contains(NSPoint(x: w.midX, y: w.midY)) } } ?? p.screen ?? TopStack.screen()
        let r = Self.spot(beside: window, size: size, visible: screen.visibleFrame, margin: BubbleController.margin)
        if r != p.frame { p.setFrame(r, display: true) }
    }

    /// Next to System Settings, never on top of its list if there's any room: right, left, under it, or else the bottom right corner.
    /// `size` has the see-through margin around it.
    nonisolated static func spot(beside w: NSRect?, size: CGSize, visible v: NSRect, margin m: CGFloat) -> NSRect {
        let see = CGSize(width: size.width - 2 * m, height: size.height - 2 * m), gap: CGFloat = 12
        var at = NSPoint(x: v.maxX - see.width - gap, y: v.minY + gap)
        if let w {
            let y = min(max(w.midY - see.height / 2, v.minY + gap), v.maxY - see.height - gap)
            if w.maxX + gap + see.width <= v.maxX { at = NSPoint(x: w.maxX + gap, y: y) }
            else if w.minX - gap - see.width >= v.minX { at = NSPoint(x: w.minX - gap - see.width, y: y) }
            else if w.minY - gap - see.height >= v.minY { at = NSPoint(x: min(max(w.midX - see.width / 2, v.minX), v.maxX - see.width), y: w.minY - gap - see.height) }
        }
        return NSRect(x: (at.x - m).rounded(), y: (at.y - m).rounded(), width: size.width, height: size.height)
    }

    func hide() {
        timer?.invalidate(); timer = nil
        panel?.close(); panel = nil
    }

    /// Also for drawing it without a panel (--viewshot).
    func pretend(_ n: PermissionNeed, _ s: HelperState, trouble t: String? = nil) { need = n; state = s; trouble = t }
    func pretend(asked a: Set<PermissionNeed>, needsHelp n: Set<PermissionNeed>) { asked = a; needsHelp = n }
}

struct PermissionPanelView: View {
    @ObservedObject var helper: PermissionHelper
    private let sky = SkyColors.glass
    private var need: PermissionNeed { helper.need }

    private var words: String {
        if need == .ai, let t = helper.trouble { return t }
        return switch helper.state.face {
        case .on, .gone: "That's on."
        case .stuck: need.help
        case .find: need.after
        }
    }

    var body: some View {
        let on = helper.state.face == .on
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(nsImage: Look.shared.picture(size: 24)).frame(width: 36, height: 36).background(.white.opacity(0.94), in: Circle()).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(need.title).font(.system(size: 12, weight: .medium)).foregroundStyle(sky.soft)
                    Text(words).font(.system(size: on ? 17 : 14.5, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button { helper.hide() } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(sky.soft).frame(width: 24, height: 24).contentShape(Rectangle()) }
                    .buttonStyle(.plain).accessibilityLabel("Close")
            }
            if need != .ai || helper.trouble == nil { SwitchRow(name: need == .ai ? need.title : "Tether", isApp: need != .ai, on: on) }
            if !on, need.canDrag {
                HStack(spacing: 12) {
                    DragIcon().frame(width: 44, height: 44).accessibilityLabel("Tether's icon, to drag into the list")
                    Text("Not in the list? Drag this icon into it.").font(.system(size: 13)).foregroundStyle(sky.soft).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !on {
                HStack(spacing: 8) {
                    if helper.state.face == .stuck {
                        if need.mayNeedReopen { Button("Reopen Tether") { SetupSteps.relaunch() }.buttonStyle(PillButton(main: true, small: true)) }
                        Button("Turn on") { helper.turnOn(need) }.buttonStyle(PillButton(main: !need.mayNeedReopen, small: true))
                    }
                    else { Button("Back to Tether") { helper.hide(); AppDelegate.openHome?() }.buttonStyle(PillButton(small: true)) }
                    if need.mayNeedReopen, helper.state.face != .stuck { Button("Reopen Tether") { SetupSteps.relaunch() }.buttonStyle(PillButton(small: true)) }
                }
            }
        }
        .padding(18)
        .frame(width: 330, alignment: .leading)
        .background(.black.opacity(0.42), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .padding(BubbleController.margin)
        .fixedSize()
        .under(sky)
        .environment(\.controlActiveState, .key)
        .onChange(of: words) { AccessibilityNotification.Announcement(need.title + ". " + words).post() }
    }
}

/// A picture of the line to look for, with its switch going on.
private struct SwitchRow: View {
    let name: String
    let isApp: Bool
    let on: Bool
    @State private var flipped = false
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        let lit = on || flipped || still || AppModel.isTest
        HStack(spacing: 10) {
            if isApp { Image(nsImage: Look.shared.appIcon(size: 28)) } else { Image(systemName: "apple.intelligence").font(.system(size: 19)).frame(width: 28, height: 28) }
            Text(name).font(.system(size: 14, weight: .medium))
            Spacer()
            Capsule(style: .circular).fill(lit ? Color(hex: 0x34c759) : .white.opacity(0.3)).frame(width: 40, height: 24)
                .overlay(alignment: lit ? .trailing : .leading) { Circle().fill(.white).padding(2) }
        }
        .padding(.horizontal, 12).frame(height: 46)
        .background(.white.opacity(0.14), in: .rect(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.22)))
        .accessibilityHidden(true)
        .task {
            while !Task.isCancelled, !AppModel.isTest { try? await Task.sleep(for: .seconds(1.4)); withAnimation(.snappy(duration: 0.3)) { flipped.toggle() } }
        }
    }
}

/// Tether's icon as a file you can drag, the same as dragging the app from Finder.
private struct DragIcon: NSViewRepresentable {
    func makeNSView(context: Context) -> IconView { IconView() }
    func updateNSView(_ v: IconView, context: Context) {}

    final class IconView: NSView, NSDraggingSource {
        private let icon = Look.shared.appIcon(size: 44)
        override func draw(_ dirty: NSRect) { icon.draw(in: bounds) }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func mouseDown(with event: NSEvent) {}
        override func mouseDragged(with event: NSEvent) {
            let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
            item.setDraggingFrame(bounds, contents: icon)
            beginDraggingSession(with: [item], event: event, source: self)
        }
        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { context == .outsideApplication ? [.copy, .link, .generic] : [] }
    }
}
