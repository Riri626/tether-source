import AppKit
import ApplicationServices
import os

/// Logs to the unified log and to ~/Library/Logs/Tether/tether.log (trimmed to the last ~2 MB).
/// Files other accounts on this Mac can't open.
enum OnlyYou {
    static func folder(_ u: URL) {
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: u.path)
    }
    static func file(_ u: URL) { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: u.path) }
}

enum Log {
    static let logger = Logger(subsystem: "dev.tether.app", category: "main")
    private static let queue = DispatchQueue(label: "dev.tether.log")
    private static let fileURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/Tether")
        OnlyYou.folder(dir)
        let file = dir.appending(path: "tether.log")
        OnlyYou.file(file)
        return file
    }()
    private static let stamp: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; return f
    }()

    // Lines can hold window titles and reminders. In the download they stay out of the Mac's shared system log.
    static func info(_ message: String) { logger.info("\(message, privacy: .private)"); write(message) }
    static func error(_ message: String) { logger.error("\(message, privacy: .private)"); write("ERROR " + message) }

    /// Waits until everything is written.
    static func finish() { queue.sync {} }

    private static func write(_ message: String) {
        if AppModel.isTest { return }   // made-up things don't belong in your log
        let line = "\(stamp.string(from: Date())) \(message)\n"
        queue.async {
            if let size = try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int, size > 2_000_000 {
                try? FileManager.default.removeItem(at: fileURL)
            }
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close()
            } else {
                try? Data(line.utf8).write(to: fileURL)
                OnlyYou.file(fileURL)
            }
        }
    }
}

/// What is in front of the user right now.
struct ActivitySnapshot: Equatable {
    var appName: String
    var bundleID: String?
    var pid: pid_t
    var windowTitle: String?
    var url: String?
    var date: Date
    /// The file in the window, as the app tells it. Only used to find that window again.
    var document: String? = nil
    /// A private browser window: never read, and neither its title nor its address is kept.
    var isPrivate = false

    /// Identifies a "context": the same app + the same (normalized) title + the same site.
    /// Lesson from Omi: strip spinners, timers and unread counts so they don't look like switches.
    var contextKey: String {
        let host = url.flatMap { URL(string: $0)?.host() } ?? ""
        return [appName, ContextDetection.normalize(windowTitle) ?? "", host].joined(separator: "|")
    }

    var oneLine: String {
        var parts = [appName]
        if let t = windowTitle, !t.isEmpty { parts.append("“\(t.prefix(90))”") }
        if let u = url { parts.append(String(u.prefix(100))) }
        return parts.joined(separator: " — ")
    }
}

enum ContextDetection {
    static func normalize(_ title: String?) -> String? {
        guard var s = title else { return nil }
        s = String(s.unicodeScalars.filter { !($0.value >= 0x2800 && $0.value <= 0x28FF) }.map(Character.init))
        s = s.filter { !"✳↻◐◑◒◓◴◷◶◵▖▘▝▗●•".contains($0) }
        for pattern in [#"\b\d{1,2}:\d{2}(:\d{2})?\b"#, #"\b\d+[×x]\d+\b"#, #"\(\d+\)"#, #"\[\d+\]"#] {
            s = s.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        // Chrome says so when a tab makes a sound or is heavy. It's still the same page.
        s = s.replacingOccurrences(of: #"( [-–—] (Audio playing|Audio muted|Camera recording|Microphone recording|Camera and microphone recording|High memory usage( [-–—] [\d.,]+ ?[KMG]B)?|Inactive tab( [-–—] [\d.,]+ ?[KMG]B freed up)?))+(?= [-–—] |$)"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? nil : s
    }
}

/// Watches the frontmost app, its focused window title (Accessibility) and the browser URL (Apple Events).
@MainActor
final class ActivityMonitor {
    var onChange: ((ActivitySnapshot) -> Void)?
    private(set) var current: ActivitySnapshot?

    private var timer: Timer?
    private var observer: NSObjectProtocol?
    private var pollInFlight = false

    func start() {
        // An app that hangs must not hold Tether up.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.7)
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        poll()
    }

    func stop() {
        timer?.invalidate(); timer = nil
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observer = nil
        current = nil
    }

    func poll() {
        guard !pollInFlight, let app = NSWorkspace.shared.frontmostApplication else { return }
        let name = app.localizedName ?? app.bundleIdentifier ?? "Unknown"
        let pid = app.processIdentifier
        let bundle = app.bundleIdentifier
        let title = Self.windowTitle(pid: pid)

        if let script = Browser.frontScript(for: bundle) {
            pollInFlight = true
            Browser.queue.async {
                let front = Browser.front(Browser.run(script))
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.pollInFlight = false
                        self.emit(Self.snapshot(name, bundle, pid, title, front.url, isPrivate: front.isPrivate))
                    }
                }
            }
        } else {
            emit(Self.snapshot(name, bundle, pid, title, nil, isPrivate: false))
        }
    }

    static func snapshot(_ name: String, _ bundle: String?, _ pid: pid_t, _ title: String?, _ url: String?, isPrivate: Bool) -> ActivitySnapshot {
        if isPrivate || Browser.isBrowser(bundle) && Browser.saysPrivate(title) {
            return ActivitySnapshot(appName: name, bundleID: bundle, pid: pid, windowTitle: nil, url: nil, date: Date(), isPrivate: true)
        }
        return ActivitySnapshot(appName: name, bundleID: bundle, pid: pid, windowTitle: title, url: url, date: Date())
    }

    private func emit(_ snap: ActivitySnapshot) {
        let changed = current?.contextKey != snap.contextKey
        var snap = snap
        snap.document = snap.isPrivate ? nil : changed ? Self.document(pid: snap.pid) : current?.document
        current = snap
        if changed { onChange?(snap) }
    }

    static func hasWindow(_ pid: pid_t) -> Bool {
        var window: CFTypeRef?
        return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as CFString, &window) == .success && window != nil
    }

    private static func document(pid: pid_t) -> String? {
        guard let w: AXUIElement = Buttons.value(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute) else { return nil }
        return Buttons.value(w, kAXDocumentAttribute)
    }

    static func windowTitle(pid: pid_t) -> String? {
        let appElement = AXUIElementCreateApplication(pid)
        var window: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &window) == .success,
           let window, CFGetTypeID(window) == AXUIElementGetTypeID() {
            var title: CFTypeRef?
            if AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title) == .success,
               let t = title as? String, !t.isEmpty {
                return t
            }
        }
        // Fallback: window name from the window server (needs Screen Recording).
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list where (w[kCGWindowOwnerPID as String] as? pid_t) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
            if let name = w[kCGWindowName as String] as? String, !name.isEmpty { return name }
        }
        return nil
    }

    /// Seconds since the last keyboard or mouse input.
    static var idleSeconds: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }
}

enum Browser {
    static let chromium: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.brave.Browser", "com.microsoft.edgemac",
        "company.thebrowser.Browser", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
    ]
    static let safari: Set<String> = ["com.apple.Safari", "com.apple.SafariTechnologyPreview"]

    static func urlScript(for bundle: String?) -> String? {
        guard let bundle else { return nil }
        if safari.contains(bundle) {
            return "tell application id \"\(bundle)\" to if (count of windows) > 0 then return URL of current tab of front window"
        }
        if chromium.contains(bundle) {
            return "tell application id \"\(bundle)\" to if (count of windows) > 0 then return URL of active tab of front window"
        }
        return nil
    }

    /// The address in front, and "private" on a second line for a private window. Safari has no way to ask.
    static func frontScript(for bundle: String?) -> String? {
        guard let bundle, chromium.contains(bundle) else { return urlScript(for: bundle) }
        let ask = bundle == "company.thebrowser.Browser" ? "if incognito of front window then set p to \"private\"" : "if ((mode of front window) as text) is not \"normal\" then set p to \"private\""
        return """
            tell application id "\(bundle)"
            if (count of windows) is 0 then return ""
            set p to ""
            try
            \(ask)
            end try
            return ((URL of active tab of front window) as text) & linefeed & p
            end tell
            """
    }

    static func front(_ answer: String?) -> (url: String?, isPrivate: Bool) {
        let l = (answer ?? "").split(separator: "\n", omittingEmptySubsequences: false)
        return (l.first.flatMap { $0.isEmpty || $0 == "missing value" ? nil : String($0) }, l.count > 1 && l[1] == "private")
    }

    /// Browsers that can't be asked put it in the title.
    static func saysPrivate(_ title: String?) -> Bool {
        (title ?? "").range(of: #"(private browsing|\(incognito\)|inprivate\]?)\)?$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Pages can be opened in these, but they don't let other apps see or change their tabs.
    static let opensOnly: Set<String> = [
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "app.zen-browser.zen", "com.kagi.kagimacOS",
        "com.duckduckgo.macos.browser", "company.thebrowser.dia", "com.openai.atlas",
    ]

    static func isKnown(_ bundle: String?) -> Bool { bundle.map { chromium.contains($0) || safari.contains($0) } ?? false }
    static func isBrowser(_ bundle: String?) -> Bool { isKnown(bundle) || bundle.map(opensOnly.contains) ?? false }

    /// The browser picked in the menu. Nil means whichever one is in use.
    static var preferred: String? {
        get { UserDefaults.standard.string(forKey: "browser").flatMap { isBrowser($0) && appURL($0) != nil ? $0 : nil } }
        set { UserDefaults.standard.set(newValue, forKey: "browser") }
    }

    static func appURL(_ bundle: String) -> URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) }

    /// Every browser on this Mac, by name.
    static func installed() -> [(id: String, name: String)] {
        chromium.union(safari).union(opensOnly).compactMap { id in
            appURL(id).map { (id, FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "")) }
        }.sorted { $0.name < $1.name }
    }

    /// The browser links open in, if Tether can talk to it.
    static var usual: String? {
        let id = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!).flatMap { Bundle(url: $0)?.bundleIdentifier }
        return isKnown(id) ? id : nil
    }

    static func isOpen(_ bundle: String) -> Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty }

    /// Scripts run one at a time, off the main thread.
    static let queue = DispatchQueue(label: "dev.tether.applescript", qos: .userInitiated)

    static func ask(_ source: String) async -> String? {
        await withCheckedContinuation { c in queue.async { c.resume(returning: run(source)) } }
    }

    static func currentURL(_ bundle: String) async -> URL? {
        guard isOpen(bundle), let script = urlScript(for: bundle) else { return nil }
        return await ask(script).flatMap(URL.init(string:))
    }

    private static func quoted(_ u: URL) -> String? {
        let s = u.absoluteString
        return s.contains("\"") || s.contains("\\") ? nil : "\"\(s)\""
    }

    /// Loads a page in the tab that's in front. False if there is no such tab.
    static func go(to u: URL, in bundle: String) async -> Bool {
        guard isOpen(bundle), let page = quoted(u) else { return false }
        let tab = safari.contains(bundle) ? "current tab" : "active tab"
        return await ask("""
            tell application id "\(bundle)"
            if (count of windows) is 0 then return "none"
            set URL of \(tab) of front window to \(page)
            activate
            return "ok"
            end tell
            """) == "ok"
    }

    /// Brings the tab you already have for this site to the front. False if you have none.
    static func showTab(for u: URL, in bundle: String) async -> Bool {
        guard isOpen(bundle), let host = Place.host(u), !host.contains("\"") else { return false }
        let isSafari = safari.contains(bundle)
        let pick = isSafari ? "set current tab of w to tab i of w" : "set active tab index of w to i"
        return await ask("""
            tell application id "\(bundle)"
            if (count of windows) is 0 then return "none"
            set u to URL of \(isSafari ? "current tab" : "active tab") of front window
            if u contains "://\(host)" or u contains "://www.\(host)" then
            activate
            return "ok"
            end if
            repeat with w in windows
            set us to URL of tabs of w
            repeat with i from 1 to count of us
            set a to item i of us
            if a is not missing value and (a contains "://\(host)" or a contains "://www.\(host)") then
            \(pick)
            set index of w to 1
            activate
            return "ok"
            end if
            end repeat
            end repeat
            return "none"
            end tell
            """) == "ok"
    }

    static func tabCount(_ bundle: String) async -> String? {
        await ask("tell application id \"\(bundle)\"\nset n to 0\nrepeat with w in windows\nset n to n + (count of tabs of w)\nend repeat\nreturn n as text\nend tell")
    }

    static func closeTab(in bundle: String) async -> Bool {
        let tab = safari.contains(bundle) ? "current tab" : "active tab"
        return await ask("tell application id \"\(bundle)\"\nclose \(tab) of front window\nreturn \"ok\"\nend tell") == "ok"
    }

    /// Gives up after 3 seconds, so a stuck browser can't hold everything else up.
    static func run(_ source: String) -> String? {
        var error: NSDictionary?
        let result = NSAppleScript(source: "with timeout of 3 seconds\n\(source)\nend timeout")?.executeAndReturnError(&error)
        if error != nil { return nil }
        return result?.stringValue
    }
}
