import SwiftUI

/// Opening Tether from Finder, Spotlight or the Dock while it's running shows its window.
final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var openHome: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let atLogin = OpenAtLogin.openedAtLogin   // only known right now
        CrashReporter.sendNewReports()
        guard !TetherApp.quietLaunch else { return }
        MainActor.assumeIsolated { Self.askToMove() }
        MainActor.assumeIsolated { Updater.shared.start() }
        // Show the window on every launch: once SwiftUI has set up its scenes and macOS has made us active
        // (before that, the window lands on another desktop when you're in a full-screen app).
        Task { @MainActor in
            for _ in 0..<15 where Self.openHome == nil || !NSApp.isActive { try? await Task.sleep(for: .milliseconds(100)) }
            if atLogin { return Log.info("[app] opened at login: window stays closed") }
            Log.info("[app] launch: opening window (active: \(NSApp.isActive))")
            Self.openHome?()
        }
    }

    /// So the log shows when Tether was closed, and that it wasn't a crash.
    func applicationWillTerminate(_ notification: Notification) { Log.info("[app] quit"); Log.finish() }

    /// Opened from the download itself, permissions would go to a copy that's gone tomorrow.
    nonisolated static func isInDownload(_ path: String) -> Bool {
        path.contains("/AppTranslocation/") || path.hasPrefix("/Volumes/") && !path.contains("/Applications/")
    }

    @MainActor private static func askToMove() {
        guard isInDownload(Bundle.main.bundlePath) else { return }
        NSApp.activate()
        let a = NSAlert()
        a.messageText = "Drag Tether into Applications, then open it from there."
        a.addButton(withTitle: "Quit")
        a.addButton(withTitle: "Not now")
        if a.runModal() == .alertFirstButtonReturn { NSApp.terminate(nil) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        MainActor.assumeIsolated { Self.openHome?() }
        return false
    }
}

@main
struct TetherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    /// Flags used for testing open no window.
    static let quietLaunch = ["--demo", "--diag", "--crashtest"].contains(where: CommandLine.arguments.contains)

    init() {
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView(model: model)
        } label: {
            MenuIcon(offTask: model.isRunning && model.call == .offTask)
        }
        .menuBarExtraStyle(.window)

        Window("Tether", id: "home") {
            HomeView(model: model).windowFullScreenBehavior(.enabled)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultLaunchBehavior(.suppressed)   // opened by AppDelegate instead, on your current desktop
        .defaultSize(width: 1240, height: 740)
    }
}

/// The menu bar icon; also hands the app delegate a way to open the window.
struct MenuIcon: View {
    let offTask: Bool
    @ObservedObject private var look = Look.shared
    @ObservedObject private var updater = Updater.shared
    @StateObject private var tone = MenuBarTone()
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(nsImage: look.menuBar(dark: tone.dark, offTask: offTask, update: updater.waiting != nil))
            .onAppear {
                tone.start()
                look.applyAppIcon()
                for n in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                    NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { _ in Task { @MainActor in TopStack.arrange() } }
                }
                NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { _ in Task { @MainActor in TopStack.arrange() } }
                AppDelegate.openHome = {
                    openWindow(id: "home")
                    NSApp.activate()
                    // At launch SwiftUI may create the window but leave it off screen: bring it forward.
                    Task {
                        try? await Task.sleep(for: .milliseconds(150))
                        for w in NSApp.windows where w.identifier?.rawValue.hasPrefix("home") == true {
                            // Opens on your current desktop, even over full screen. Not while it has a space of its own.
                            let moves = !w.styleMask.contains(.fullScreen)
                            if moves { w.collectionBehavior.remove(.fullScreenPrimary); w.collectionBehavior.insert(.moveToActiveSpace) }
                            w.makeKeyAndOrderFront(nil)
                            w.orderFrontRegardless()
                            if moves { w.collectionBehavior.remove(.moveToActiveSpace) }
                            // A menu bar app's windows can't go full screen unless they ask to. Asked once it's on your desktop.
                            w.collectionBehavior.remove([.fullScreenNone, .fullScreenAuxiliary])
                            w.collectionBehavior.insert(.fullScreenPrimary)
                            Log.info("[app] window: full screen \(w.collectionBehavior.contains(.fullScreenPrimary) ? "allowed" : "not allowed")")
                        }
                    }
                }
            }
    }
}
