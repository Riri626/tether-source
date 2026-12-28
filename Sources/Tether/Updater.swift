import AppKit
import Combine
import CoreAudio
import Sparkle
import SwiftUI

/// One-click updates with Sparkle. Tether checks the release feed once a day (SUFeedURL in Info.plist);
/// each update must be signed with Tether's update key (SUPublicEDKey), so only real releases install.
/// Only the public build updates itself: a dev build is signed differently and would lose its permissions.
///
/// A menu bar app's windows can open behind others, so when a daily check finds something Tether says so in its own bar.
/// "Update" then does Sparkle's normal check, which brings its window to the front.
@MainActor
final class Updater: NSObject, ObservableObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    static let shared = Updater()

    /// Only the official download has an update address. A copy you build yourself doesn't update itself.
    static let isEnabled = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil

    weak var model: AppModel?
    @Published private(set) var canCheck = false
    /// The version to update to, until it's installed or skipped.
    @Published private(set) var waiting: UpdateState.Found?
    private var state = UpdateState() { didSet { if waiting != state.found { waiting = state.found }; save() } }
    private var controller: SPUStandardUpdaterController?
    private var timer: Timer?
    private var wanted = false, ready: AnyCancellable?
    private static let key = "updateState"

    func start() {
        guard Self.isEnabled, controller == nil else { return }
        if let d = UserDefaults.standard.data(forKey: Self.key), let s = try? JSONDecoder().decode(UpdateState.self, from: d) { state = s }
        state.opened(build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0")
        let c = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        controller = c
        c.updater.publisher(for: \.canCheckForUpdates).receive(on: RunLoop.main).assign(to: &$canCheck)
        ready = c.updater.publisher(for: \.canCheckForUpdates).receive(on: RunLoop.main).sink { [weak self] ok in
            MainActor.assumeIsolated { if ok, self?.wanted == true { self?.wanted = false; self?.checkNow() } }
        }
        Log.info("[update] checking \(c.updater.automaticallyChecksForUpdates ? "daily" : "only when asked") — version \(Self.version)")
        if CommandLine.arguments.contains("--checkupdates") { checkNow() }
        // Sparkle wants this right after starting; its daily schedule goes on from here.
        else if c.updater.automaticallyChecksForUpdates, UpdateState.checkOnOpening(last: c.updater.lastUpdateCheckDate, now: Date()) { c.updater.checkForUpdatesInBackground() }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.askIfDue() } }
    }

    /// "Check for updates" and "Update": shows what's new and an Install button, or "You're up to date".
    func checkNow() {
        guard let controller else { return }
        NSApp.activate()
        // Sparkle is just checking by itself and would ignore this: do it right after.
        guard controller.updater.canCheckForUpdates else { wanted = true; return }
        controller.checkForUpdates(nil)
    }

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    private func save() {
        guard Self.isEnabled, !AppModel.isTest, let d = try? JSONEncoder().encode(state) else { return }
        UserDefaults.standard.set(d, forKey: Self.key)
    }

    /// Made-up version, for drawing screens.
    func pretend(_ f: UpdateState.Found?) { waiting = f }

    // MARK: Saying so

    private func askIfDue() {
        guard state.shouldAsk(now: Date(), quiet: false), canCheck, !busy, let f = state.found else { return }
        state.asked(now: Date())
        Log.info("[update] telling about \(f.version)")
        BubbleController.shared.show(Self.bar(f, update: { [weak self] in self?.checkNow() }, later: { [weak self] in self?.state.asked(now: Date()) }))
    }

    /// Not now: a break, the tutorial, a full-screen call, another bar, or nobody at the Mac.
    private var busy: Bool {
        model?.quiet == true || model?.breakUntil.map { $0 > Date() } == true || BubbleController.shared.panel != nil || TopBar.shared.panel != nil
            || ActivityMonitor.idleSeconds > 60 || NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.loginwindow" || FullScreenCall.isOn
    }

    static func bar(_ f: UpdateState.Found, update: @escaping () -> Void, later: @escaping () -> Void) -> Bubble {
        Bubble(kind: .info, title: "Update", message: "Tether \(f.version) is ready." + (f.news.map { "\nNew: \($0)" } ?? ""),
               actions: [BubbleAction(label: "Update", primary: true, run: update), BubbleAction(label: "Later", run: later)], seconds: 20, isQuestion: true)
    }

    // MARK: From Sparkle

    private nonisolated func note(_ item: SUAppcastItem) {
        let f = UpdateState.Found(version: String(item.displayVersionString.prefix(20)), build: item.versionString, news: UpdateState.news(from: item.itemDescription))
        MainActor.assumeIsolated { Log.info("[update] found \(f.version)"); state.found(f) }
    }

    /// A check of its own found a version: remember it and end that check here, before Sparkle opens a window behind yours.
    /// Holding Sparkle's session open until you answer would stop the daily checks, and go on to download an old version.
    /// Checks you ask for, and updates Sparkle downloads by itself because you ticked that, go on as always.
    nonisolated func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        note(item)
        if updateCheck == .updatesInBackground, !updater.automaticallyDownloadsUpdates {
            throw NSError(domain: SUSparkleErrorDomain, code: Int(SUError.installationCanceledError.rawValue), userInfo: [NSLocalizedDescriptionKey: "Tether tells about this version itself."])
        }
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) { MainActor.assumeIsolated { state.nothing() } }

    nonisolated func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate item: SUAppcastItem, state s: SPUUserUpdateState) {
        MainActor.assumeIsolated { state.asked(now: Date()); if choice == .skip { state.nothing() } }
    }

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    /// Only for an update Sparkle already downloaded by itself: that one waits, and "Update" brings its window to the front.
    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool { false }

    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state s: SPUUserUpdateState) {
        note(update)
        if s.userInitiated { MainActor.assumeIsolated { state.asked(now: Date()) } }
    }
}

/// "Tether 0.1.7 is ready", in the menu and under the window's tabs until it's installed or skipped.
struct UpdateRow: View {
    @ObservedObject private var updater = Updater.shared
    @Environment(\.sky) private var sky
    var before: () -> Void = {}

    var body: some View {
        if let f = updater.waiting {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(sky.accent).accessibilityHidden(true)
                Text("Tether \(f.version) is ready").lineLimit(1)
                Spacer(minLength: 8)
                Button("Update") { before(); updater.checkNow() }.buttonStyle(PillButton(small: true))
            }
            .font(.system(size: 14, weight: .medium))
        }
    }
}

/// The microphone is on and the window in front fills the screen. Needs no permission.
enum FullScreenCall {
    @MainActor static var isOn: Bool {
        guard micOn, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return false }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let windows = list.filter { $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0 }
            .compactMap { ($0[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }?.size }
        return NSScreen.screens.contains { s in windows.contains { fills($0, screen: s.frame.size, notch: s.safeAreaInsets.top) } }
    }

    nonisolated static func fills(_ w: CGSize, screen: CGSize, notch: CGFloat) -> Bool { w.width >= screen.width && w.height >= screen.height - notch }

    private static var micOn: Bool {
        func read<T: FixedWidthInteger>(_ from: AudioObjectID, _ what: AudioObjectPropertySelector, _ start: T) -> T {
            var at = AudioObjectPropertyAddress(mSelector: what, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var value = start, size = UInt32(MemoryLayout<T>.size)
            return AudioObjectGetPropertyData(from, &at, 0, nil, &size, &value) == noErr ? value : start
        }
        let mic = read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, AudioObjectID(0))
        return mic != 0 && read(mic, kAudioDevicePropertyDeviceIsRunningSomewhere, UInt32(0)) != 0
    }
}
