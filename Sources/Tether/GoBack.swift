import AppKit
import ApplicationServices
import SwiftUI

/// The countdown on a nudge. The bar shows it and the switch waits for it, so the two can't disagree.
@MainActor
final class BackClock: ObservableObject {
    /// When Tether takes you back. Nil once you've said stay.
    @Published var at: Date?
    init(at: Date?) { self.at = at }

    nonisolated static func words(left: TimeInterval?) -> String {
        guard let left else { return "Okay, staying here." }
        let n = Int(left.rounded(.up))
        return n > 0 ? "Taking you back in \(n) second\(n == 1 ? "" : "s")." : "Taking you back…"
    }
}

struct BackLine: View {
    @ObservedObject var clock: BackClock
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { t in
            Text(BackClock.words(left: clock.at?.timeIntervalSince(t.date))).monospacedDigit()
        }
    }
}

/// Takes you back to the window, tab or document you were working in, and checks that you got there.
enum GoBack {
    // MARK: Whether to go

    /// Everything that counts while the seconds run down.
    struct Look {
        var work: ActivitySnapshot
        /// Where you were when the nudge came.
        var off: ActivitySnapshot
        var now: ActivitySnapshot?
        /// What Tether thinks of the screen in front. Nil until it has looked.
        var verdict: FocusCall?
        var left: TimeInterval
        var idle: TimeInterval = 0
        /// Seconds since your last key.
        var typed: TimeInterval = 60
        var locked = false
        /// Control is still set to “On its own too”, and you're not on a break.
        var allowed = true
    }

    enum Next: Equatable { case wait, go, stop(String) }

    /// Nobody has touched the Mac for this long: you've left. Someone watching a video hasn't.
    static let goneAfter: TimeInterval = 300
    /// How long it waits past zero to find out what a screen you've just opened is.
    static let grace: TimeInterval = 5
    static let lockScreens: Set<String> = ["com.apple.loginwindow", "com.apple.ScreenSaver.Engine"]

    static func next(_ l: Look) -> Next {
        guard l.allowed else { return .stop("no longer wanted") }
        guard let now = l.now, !l.locked, l.idle < goneAfter, !lockScreens.contains(now.bundleID ?? "") else { return .stop("you're away") }
        if l.left < -2 * grace { return .stop("the Mac was asleep") }
        if ControlRules.system.contains(now.bundleID ?? "") { return .stop("macOS is asking something") }
        if now.bundleID == ControlRules.own { return .stop("you're in Tether") }
        if isSame(now, l.work) || l.verdict == .onTask { return .stop("you're back at work") }
        // The next video or an unread count is still the same distraction, whatever Tether thinks for a moment.
        if !isSamePlace(now, l.off) {
            if l.verdict == .neutral { return .stop("you left the distraction") }
            if l.verdict == nil { return l.left > -grace ? .wait : .stop("can't tell what this is") }
        }
        if l.left > 0 { return .wait }
        // Not in the middle of a sentence: the rest of it would land in your work.
        if l.typed < 1.5 { return l.left > -2 * grace + 0.5 ? .wait : .stop("you're typing") }
        return .go
    }

    /// The very same screen.
    static func isSame(_ a: ActivitySnapshot, _ b: ActivitySnapshot) -> Bool {
        a.contextKey == b.contextKey || a.pid == b.pid && a.url != nil && a.url == b.url
    }

    /// The same site, or the same app if it isn't a browser.
    static func isSamePlace(_ a: ActivitySnapshot, _ b: ActivitySnapshot) -> Bool {
        guard a.pid == b.pid else { return false }
        if let there = host(b) { return a.url == nil || host(a) == there }   // a busy browser sometimes doesn't answer
        return Browser.isBrowser(b.bundleID) ? a.contextKey == b.contextKey : true
    }

    private static func host(_ s: ActivitySnapshot) -> String? { Place.host(s.url.flatMap(URL.init(string:))) }

    /// The last thing you worked in that isn't the screen you're on.
    static func target(last: ActivitySnapshot?, before: [(snapshot: ActivitySnapshot, call: FocusCall?)], from off: ActivitySnapshot?) -> ActivitySnapshot? {
        guard let last else { return nil }
        guard let off else { return last }
        return ([last] + before.reversed().filter { $0.call == .onTask }.map(\.snapshot)).first { !isSame($0, off) }
    }

    /// Whether it can be promised. `window`: one that fits is open now; only asked when both are in the same app.
    static func isPossible(_ work: ActivitySnapshot, from off: ActivitySnapshot?, running: Bool, installed: Bool, window: () -> Bool) -> Bool {
        if let off, isSame(work, off) { return false }
        guard running else { return installed }
        if Browser.isKnown(work.bundleID), page(work) != nil { return true }
        return work.pid != off?.pid || window()
    }

    @MainActor static func isPossible(_ work: ActivitySnapshot, from off: ActivitySnapshot?) -> Bool {
        isPossible(work, from: off, running: app(for: work) != nil, installed: work.bundleID.flatMap(Browser.appURL) != nil) {
            window(in: windows(of: work.pid).map(\.info), for: work) != nil
        }
    }

    // MARK: Which window, which tab

    static func page(_ s: ActivitySnapshot) -> URL? {
        s.url.flatMap(URL.init(string:)).flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") && $0.host() != nil ? $0 : nil }
    }

    /// The file that was open, if it's an ordinary document. A terminal's “document” is only its folder.
    static func document(_ s: ActivitySnapshot) -> URL? {
        guard !ControlRules.terminals.contains(s.bundleID ?? ""), !Browser.isBrowser(s.bundleID),
              let u = s.document.flatMap(URL.init(string:)), u.isFileURL, Files.isDocument(u) else { return nil }
        return u
    }

    struct Win: Equatable { var title: String?; var document: String? }

    /// The window you had: the same file, the same title, or else the only one that shares a part of its title.
    static func window(in all: [Win], for s: ActivitySnapshot) -> Int? {
        func parts(_ t: String?) -> Set<String> {
            var p = Set((ContextDetection.normalize(t) ?? "").replacingOccurrences(of: " – ", with: " — ").replacingOccurrences(of: " - ", with: " — ")
                .components(separatedBy: " — ").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { $0.count >= 4 })
            p.subtract([s.appName.lowercased(), "edited", "locked", "saved"])
            return p
        }
        let clean = ContextDetection.normalize(s.windowTitle), mine = parts(s.windowTitle)
        let scores = all.map { w -> Int in
            var n = 0
            if let d = s.document, !d.isEmpty, w.document == d { n += 8 }
            if let clean, ContextDetection.normalize(w.title) == clean { n += w.title == s.windowTitle ? 5 : 4 }
            // In a browser a shared part is only the site or the browser's own name, not your page.
            else if !Browser.isBrowser(s.bundleID), !mine.isDisjoint(with: parts(w.title)) { n += 1 }
            return n
        }
        guard let best = scores.max(), best > 0 else { return nil }
        let top = scores.indices.filter { scores[$0] == best }
        return best == 1 && top.count > 1 ? nil : top[0]
    }

    struct Tab: Equatable { var window: Int; var index: Int; var url: String; var title: String }

    /// The tab you had: the same address, or the same site under the same title. Another video on the same site isn't it.
    static func tab(in all: [Tab], for s: ActivitySnapshot, avoiding off: String?) -> Int? {
        guard let want = s.url else { return nil }
        if let i = all.firstIndex(where: { $0.url == want }) { return i }
        func plain(_ u: String) -> String {
            let p = String(u.prefix { $0 != "#" })
            return p.hasSuffix("/") ? String(p.dropLast()) : p
        }
        let others = all.indices.filter { all[$0].url != off }
        if let i = others.first(where: { plain(all[$0].url) == plain(want) }) { return i }
        guard let title = ContextDetection.normalize(s.windowTitle), let site = host(s) else { return nil }
        return others.first {
            guard Place.host(URL(string: all[$0].url)) == site, let t = ContextDetection.normalize(all[$0].title), t.count >= 4 else { return false }
            // Two “Untitled document”s are two documents.
            if let a = DocNames.documentAddress(all[$0].url), let b = DocNames.documentAddress(want), a != b { return false }
            return title == t || title.hasPrefix(t + " - ") || title.hasSuffix(" — " + t)   // “Title - Google Chrome”, “School — Title”
        }
    }

    static func tabs(from text: String) -> [Tab] {
        text.split(separator: "\u{1E}").compactMap { line in
            let f = line.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 4, let w = Int(f[0]), let i = Int(f[1]) else { return nil }
            return Tab(window: w, index: i, url: f[2], title: f[3])
        }
    }

    // MARK: Going there

    enum Result: Equatable {
        case back
        /// There, but not quite how you left it.
        case note(String)
        case problem(String)
    }

    @MainActor static func app(for s: ActivitySnapshot) -> NSRunningApplication? {
        // The number may belong to another app by now.
        if let a = NSRunningApplication(processIdentifier: s.pid), !a.isTerminated, s.bundleID == nil || a.bundleIdentifier == s.bundleID { return a }
        return s.bundleID.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first { !$0.isTerminated } }
    }

    @MainActor static func go(to s: ActivitySnapshot, from off: ActivitySnapshot?) async -> Result {
        let name = s.appName, stuck = Result.problem("\(name) didn't come to the front. Try its icon in the Dock.")
        guard let app = app(for: s) else { return await reopen(s) }
        if let b = app.bundleIdentifier, Browser.isKnown(b), let page = page(s) {
            var shown = false
            for _ in 0..<2 where !Task.isCancelled {   // tabs can move while it looks
                guard let all = await Browser.tabs(in: b).map(tabs(from:)) else { continue }
                guard let i = tab(in: all, for: s, avoiding: off?.url) else { break }
                guard await Browser.show(all[i], in: b) else { continue }
                guard await bringToFront(app) else { return stuck }
                shown = true
                // Is that really the page on top now?
                if let u = await Browser.currentURL(b), Place.host(u) == Place.host(page), u.absoluteString != off?.url { return .back }
            }
            if Task.isCancelled { return .back }
            if shown { return .note("\(name) is back, but another page may be on top.") }
            return await open(page, with: b) ? .note("I couldn't find that tab, so I opened the page again.") : .problem("I couldn't find that tab, and the page didn't open.")
        }
        let pid = app.processIdentifier
        var found = await raise(s, in: pid)
        guard await bringToFront(app) else { return stuck }
        if s.windowTitle == nil && s.document == nil { return .back }
        // Windows in another full-screen space only show up once you're there, or in the app's Window menu.
        for attempt in 0..<4 where !Task.isCancelled {
            if found, await isFocused(s, in: pid) { return .back }
            if !found, attempt == 1, let t = s.windowTitle { await Task.detached { pickInWindowMenu(t, of: pid) }.value }
            try? await Task.sleep(for: .milliseconds(250))
            found = await raise(s, in: pid)
        }
        if Task.isCancelled { return .back }
        if found { return await isFocused(s, in: pid) ? .back : .note("\(name) is back, but another of its windows may be on top.") }
        if let d = document(s), let u = app.bundleURL, await open(d, at: u, bundle: app.bundleIdentifier) { return .note("I opened \(d.lastPathComponent) again.") }
        // Its only window, under a new title. A browser's may show any page by now.
        if Browser.isBrowser(app.bundleIdentifier) { return .note("\(name) is back, but another page may be on top.") }
        let count = await Task.detached { windows(of: pid).count }.value
        if pid != off?.pid, count == 1 { return .back }
        return pid == off?.pid ? .problem("I can't find the \(name) window you had. It may be closed.") : .note("\(name) is back, but I can't find the window you had.")
    }

    /// The app was quit since.
    @MainActor private static func reopen(_ s: ActivitySnapshot) async -> Result {
        let gone = Result.problem("\(s.appName) isn't open any more, and I couldn't open it again.")
        guard let b = s.bundleID, let u = Browser.appURL(b) else { return gone }
        if Browser.isBrowser(b), let page = page(s) { return await open(page, with: b) ? .note("\(s.appName) was closed, so I opened the page again.") : gone }
        if let d = document(s), await open(d, at: u, bundle: b) { return .note("I opened \(d.lastPathComponent) again.") }
        let c = NSWorkspace.OpenConfiguration()
        c.activates = true
        guard (try? await NSWorkspace.shared.openApplication(at: u, configuration: c)) != nil, await isInFront(b, within: 5) else { return gone }
        return .note("\(s.appName) was closed, so I opened it again.")
    }

    @MainActor private static func open(_ page: URL, with bundle: String) async -> Bool {
        guard let u = Browser.appURL(bundle) else { return false }
        return await open(page, at: u, bundle: bundle)
    }

    @MainActor private static func open(_ what: URL, at app: URL, bundle: String?) async -> Bool {
        let c = NSWorkspace.OpenConfiguration()
        c.activates = true
        guard (try? await NSWorkspace.shared.open([what], withApplicationAt: app, configuration: c)) != nil else { return false }
        return await isInFront(bundle, within: 5)
    }

    @MainActor private static func isInFront(_ bundle: String?, within seconds: Double) async -> Bool {
        await wait(seconds) { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundle }
    }

    @MainActor private static func wait(_ seconds: Double, for ok: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !ok() {
            guard Date() < end, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    /// Asking an app to activate is only a request when you aren't in front yourself, so this opens it like the Dock does,
    /// looks whether it worked, and tries another way if not.
    @MainActor private static func bringToFront(_ app: NSRunningApplication) async -> Bool {
        let pid = app.processIdentifier
        func there() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
        if app.isHidden { app.unhide() }
        if there() { return true }
        if let u = app.bundleURL {
            let c = NSWorkspace.OpenConfiguration()
            c.activates = true; c.addsToRecentItems = false
            _ = try? await NSWorkspace.shared.openApplication(at: u, configuration: c)
            if await wait(1, for: there) { return true }
        }
        if Task.isCancelled { return false }
        await Task.detached { _ = AXUIElementSetAttributeValue(element(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue) }.value
        app.activate()
        return await wait(1.5, for: there)
    }

    // MARK: Windows, through Accessibility

    private static func element(_ pid: pid_t) -> AXUIElement {
        let e = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(e, 1)
        return e
    }

    private static func windows(of pid: pid_t) -> [(element: AXUIElement, info: Win)] {
        let app = element(pid)
        var all: [AXUIElement] = Buttons.value(app, kAXWindowsAttribute) ?? []
        // These two are also known when they're in another space.
        for a in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            if let w: AXUIElement = Buttons.value(app, a), !all.contains(where: { CFEqual($0, w) }) { all.append(w) }
        }
        return all.filter { (Buttons.value($0, kAXRoleAttribute) as String?) == kAXWindowRole }
            .map { ($0, Win(title: Buttons.value($0, kAXTitleAttribute), document: Buttons.value($0, kAXDocumentAttribute))) }
    }

    /// Puts the right window on top of the app's others, out of the Dock if it's there. False if it isn't there.
    private static func raise(_ s: ActivitySnapshot, in pid: pid_t) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let all = windows(of: pid)
            guard let i = window(in: all.map(\.info), for: s) else { return false }
            let w = all[i].element
            if Buttons.value(w, kAXMinimizedAttribute) == true { AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse) }
            AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(w, kAXRaiseAction as CFString)
            return true
        }.value
    }

    private static func isFocused(_ s: ActivitySnapshot, in pid: pid_t) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let all = windows(of: pid)
            guard let i = window(in: all.map(\.info), for: s), let f: AXUIElement = Buttons.value(element(pid), kAXFocusedWindowAttribute) else { return false }
            return CFEqual(all[i].element, f)
        }.value
    }

    /// Whether a line in a Window menu is your window and not a command.
    static func isWindowItem(_ item: String, for title: String) -> Bool {
        item == title && title.count >= 4 && !["zoom", "minimize", "minimise", "center", "fill"].contains(title.lowercased())
            && ControlRules.verdict(.click(title), front: nil, secureField: false) == .fine
    }

    private static func pickInWindowMenu(_ title: String, of pid: pid_t) {
        guard let bar: AXUIElement = Buttons.value(element(pid), kAXMenuBarAttribute) else { return }
        func kids(_ e: AXUIElement) -> [AXUIElement] { Buttons.value(e, kAXChildrenAttribute) ?? [] }
        func name(_ e: AXUIElement) -> String { Buttons.value(e, kAXTitleAttribute) ?? "" }
        guard let menu = kids(bar).first(where: { name($0) == "Window" }).flatMap({ kids($0).first }),
              let item = kids(menu).first(where: { isWindowItem(name($0), for: title) }) else { return }
        AXUIElementPerformAction(item, kAXPressAction as CFString)
    }
}

extension Browser {
    /// Every open tab, for `GoBack.tabs(from:)`. Nil if the browser didn't answer.
    static func tabs(in bundle: String) async -> String? {
        guard isOpen(bundle) else { return nil }
        return await ask(tabsScript(bundle))
    }

    static func tabsScript(_ bundle: String) -> String {
        """
        set f to character id 31
        set e to character id 30
        set out to ""
        set n to 0
        tell application id "\(bundle)"
        repeat with w in windows
        set n to n + 1
        try
        set us to URL of tabs of w
        set ts to \(safari.contains(bundle) ? "name" : "title") of tabs of w
        repeat with i from 1 to count of us
        set out to out & n & f & i & f & ((item i of us) as text) & f & ((item i of ts) as text) & e
        end repeat
        end try
        end repeat
        end tell
        return out
        """
    }

    /// Brings exactly this tab to the front. False if it has moved since.
    static func show(_ t: GoBack.Tab, in bundle: String) async -> Bool {
        guard isOpen(bundle), let s = showScript(t, in: bundle) else { return false }
        return await ask(s) == "ok"
    }

    static func showScript(_ t: GoBack.Tab, in bundle: String) -> String? {
        guard !t.url.contains("\""), !t.url.contains("\\"), !t.url.contains(where: \.isNewline) else { return nil }
        let isSafari = safari.contains(bundle)
        let pick = isSafari ? "set current tab of w to tab \(t.index) of w"
            : bundle == "company.thebrowser.Browser" ? "tell tab \(t.index) of w to select" : "set active tab index of w to \(t.index)"
        return """
            tell application id "\(bundle)"
            set w to window \(t.window)
            if ((URL of tab \(t.index) of w) as text) is not "\(t.url)" then return "moved"
            \(pick)
            try
            set \(isSafari ? "miniaturized" : "minimized") of w to false
            end try
            try
            set index of w to 1
            end try
            activate
            return "ok"
            end tell
            """
    }
}
