import AppKit

/// Where you are and what was just done, so a follow-up like "now search for cats" goes on in the same tab
/// instead of starting over. Built fresh for every sentence.
struct Place {
    struct App: Equatable { var name: String; var pid: pid_t }

    /// The app in front.
    var app: String?
    /// The browser to use: the one in front, or the one Tether last opened a page in.
    var browser: String?
    var browserInFront = false
    /// The browser picked in the menu, if any: new pages always go there.
    var preferred: String?
    /// The page in that browser's front tab. Nil when unknown.
    var url: URL?
    /// What Tether did last, and the last page and search it opened.
    var last: [ControlAction] = []
    var lastURL: URL?
    var lastSearch: String?
    var previous: App?
    var running: [App] = []

    static func host(_ u: URL?) -> String? {
        guard let h = u?.host()?.lowercased() else { return nil }
        for p in ["www.", "m."] where h.hasPrefix(p) { return String(h.dropFirst(p.count)) }
        return h
    }

    var isBlank: Bool {
        guard browser != nil, let u = url?.absoluteString else { return false }
        return u.isEmpty || u == "about:blank" || u.hasPrefix("chrome://newtab") || u.hasPrefix("chrome://new-tab-page") || u.hasPrefix("favorites://") || u.hasPrefix("edge://newtab")
    }

    /// The site you're looking at, if Tether knows how to search it.
    var site: Site? { browserInFront ? Site.all.first { $0.host == Self.host(url) } : nil }

    /// A page to go to. The tab in front is used if it's already on that site or empty; a search may also take over the
    /// tab Tether itself opened. Anything else you have open is left alone.
    func go(to u: URL, search: Bool = false) -> ControlAction {
        guard browser != nil, let here = url, preferred == nil || preferred == browser else { return .openURL(u) }
        let sameSite = Self.host(here) == Self.host(u)
        let ours = search && lastURL != nil && Self.host(lastURL) == Self.host(here)
        return browserInFront && (isBlank || sameSite || ours) || !browserInFront && ours && sameSite ? .goTo(u) : .openURL(u)
    }

    /// How things will be after this step, for planning the next one.
    mutating func apply(_ a: ControlAction) {
        last = [a]
        switch a {
        case .openURL(let u), .goTo(let u), .showTab(_, let u, _):
            browser = preferred ?? browser ?? Browser.usual
            browserInFront = browser != nil
            url = u; lastURL = u
            if let q = ControlPlanner.searched(u) { lastSearch = q }
        case .openApp(let name), .bringBack(_, let name):
            app = name
            let id = Installed.app(named: name).flatMap { Bundle(url: $0.url)?.bundleIdentifier }
            browserInFront = Browser.isKnown(id)
            if browserInFront { browser = id }
            url = nil
        case .press(let k) where k.code == 17 && k.flags == .maskCommand && browserInFront:
            url = URL(string: "about:blank")
        case .closeTab, .closeWindow, .quitApp: url = nil
        default: break
        }
    }
}

/// Sites Tether can search directly.
struct Site: Equatable {
    let names: [String], title: String, host: String, search: String, key: String

    static let all = [
        Site(names: ["youtube", "yt", "you tube"], title: "YouTube", host: "youtube.com", search: "https://www.youtube.com/results", key: "search_query"),
        Site(names: ["google"], title: "Google", host: "google.com", search: "https://www.google.com/search", key: "q"),
        Site(names: ["google drive", "drive"], title: "Google Drive", host: "drive.google.com", search: "https://drive.google.com/drive/search", key: "q"),
        Site(names: ["amazon"], title: "Amazon", host: "amazon.com", search: "https://www.amazon.com/s", key: "k"),
        Site(names: ["wikipedia", "wiki"], title: "Wikipedia", host: "en.wikipedia.org", search: "https://en.wikipedia.org/w/index.php", key: "search"),
        Site(names: ["reddit"], title: "Reddit", host: "reddit.com", search: "https://www.reddit.com/search/", key: "q"),
        Site(names: ["github", "git hub"], title: "GitHub", host: "github.com", search: "https://github.com/search", key: "q"),
        Site(names: ["ebay"], title: "eBay", host: "ebay.com", search: "https://www.ebay.com/sch/i.html", key: "_nkw"),
        Site(names: ["netflix"], title: "Netflix", host: "netflix.com", search: "https://www.netflix.com/search", key: "q"),
        Site(names: ["khan academy"], title: "Khan Academy", host: "khanacademy.org", search: "https://www.khanacademy.org/search", key: "page_search_query"),
    ]

    static func named(_ s: String) -> Site? {
        let t = s.lowercased().trimmingCharacters(in: .whitespaces)
        return all.first { $0.names.contains(t) }
    }

    /// For patterns: longest names first, so "google drive" isn't read as "google".
    static let pattern = "(?:" + all.flatMap(\.names).sorted { $0.count > $1.count }.joined(separator: "|") + ")"

    func url(for words: String) -> URL {
        var c = URLComponents(string: search)!
        c.queryItems = [URLQueryItem(name: key, value: words)]
        return c.url!
    }
}
