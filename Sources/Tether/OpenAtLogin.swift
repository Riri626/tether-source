import AppKit
import ServiceManagement

/// Tether can only catch what happens while it's open, so it opens when you log in. macOS lists it under Login Items.
@MainActor
enum OpenAtLogin {
    static var isOn: Bool { SMAppService.mainApp.status == .enabled }

    /// Returns what went wrong, or nil.
    @discardableResult
    static func set(_ on: Bool) -> String? {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            Log.info("[login] opens at login: \(isOn)")
            if on, SMAppService.mainApp.status == .requiresApproval { return "Allow Tether in System Settings › General › Login Items." }
            return nil
        } catch {
            Log.error("[login] \(error.localizedDescription)")
            return error.localizedDescription
        }
    }

    /// Turned on once, after the tutorial. Turned off by you, it stays off.
    static func firstTime() {
        let d = UserDefaults.standard
        guard !AppModel.isTest, !d.bool(forKey: "loginSet"), Bundle.main.bundlePath.hasPrefix("/Applications/") else { return }
        d.set(true, forKey: "loginSet")
        set(true)
    }

    /// macOS opened Tether because you logged in, so its window stays closed. Only known while the app is launching.
    static var openedAtLogin: Bool {
        let e = NSAppleEventManager.shared().currentAppleEvent
        return e?.eventID == kAEOpenApplication && e?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}
