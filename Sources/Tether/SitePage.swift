import Foundation

/// Tells a site's own title ("GitHub · Where software is built") from the name of something you're working on.
enum SitePage {
    /// Hosts whose name isn't what the site calls itself.
    private static let aliases: [String: [String]] = [
        "developer.mozilla.org": ["mdn", "mdn web docs"], "mail.google.com": ["gmail"], "news.ycombinator.com": ["hacker news"],
        "aws.amazon.com": ["aws", "amazon web services"], "console.aws.amazon.com": ["aws", "console home"], "portal.azure.com": ["microsoft azure"],
        "nytimes.com": ["the new york times"], "wsj.com": ["the wall street journal"], "ocw.mit.edu": ["mit opencourseware"],
        "x.com": ["x", "twitter"], "bbc.co.uk": ["bbc"], "gov.uk": ["gov.uk"], "irs.gov": ["internal revenue service"], "npmjs.com": ["npm"],
        "office.com": ["microsoft 365", "office"], "outlook.live.com": ["outlook"], "outlook.office.com": ["outlook"], "claude.ai": ["claude"],
        "docs.google.com": ["google docs", "google sheets", "google slides", "google forms"], "workspace.google.com": ["gmail", "google docs", "google sheets", "google slides", "google drive"],
        "onedrive.live.com": ["onedrive"], "bing.com": ["microsoft bing"], "live.com": ["microsoft"], "cloud.microsoft": ["microsoft 365", "microsoft 365 copilot"],
        "wikipedia.org": ["wikipédia", "विकिपीडिया", "ウィキペディア", "维基百科", "維基百科", "위키백과", "ويكيبيديا", "википедия"],
        "taobao.com": ["淘宝网"], "baidu.com": ["百度", "百度一下"], "bilibili.com": ["哔哩哔哩"], "creativecloud.adobe.com": ["adobe creative cloud"], "app.diagrams.net": ["draw io"],
    ]

    /// Words that, alone, only say which part of a site you're on.
    private static let plain: Set<String> = [
        "home", "homepage", "home page", "main page", "start", "start page", "new tab", "welcome", "dashboard", "overview", "settings", "preferences",
        "account", "my account", "your account", "account home", "account settings", "user settings", "profile", "your profile", "notifications", "inbox",
        "login", "log in", "sign in", "sign up", "register", "log out", "search", "projects", "all projects", "your repositories", "repositories",
        "your library", "library", "my drive", "shared with me", "recent", "files", "all files", "your work", "messages", "feed", "explore", "discover",
        "help", "help center", "support", "about", "about us", "contact", "contact us", "menu", "loading", "untitled", "history", "downloads",
        "bookmarks", "extensions", "recent download history", "download history", "error", "page not found", "404", "not found", "billing", "security",
        "official site", "official website", "newest questions", "new chat", "calendar", "teams", "boards", "workspace", "my courses", "courses",
    ]

    /// The same words in other languages, and windows every app has.
    private static let plainToo: Set<String> = [
        "accueil", "inicio", "início", "startseite", "ホーム", "首页", "홈", "الرئيسية", "mon drive", "mi unidad", "meu drive", "meine ablage", "マイドライブ",
        "configuración", "configurações", "configurações da conta", "paramètres", "einstellungen", "設定", "设置", "설정", "الإعدادات",
        "ログイン", "登录", "로그인", "iniciar sesión", "connexion", "anmelden", "entrar", "تسجيل الدخول",
        "recents", "airdrop", "open", "save", "save as", "print", "picture in picture", "choose a template", "choose a template for your new project",
        "document gallery", "privacy security", "privacy and security", "general", "tab", "drafts", "subscriptions", "friends", "edit profile", "summary", "accounts",
        "my files", "your projects", "my projects", "web player", "log in or sign up", "problem loading page", "just a moment", "bad gateway", "online latex editor",
        "service unavailable", "internal server error", "this site can t be reached", "server not found", "access denied", "are you a robot", "official site",
    ]
    private static let mailFolders: Set<String> = ["inbox", "drafts", "sent", "sent mail", "spam", "starred", "mail", "archive", "trash", "recibidos", "enviados", "caixa de entrada", "boîte de réception", "posteingang", "受信トレイ", "收件箱", "받은편지함"]
    /// These keep their front address while a file or message is open.
    private static let editors = ["excalidraw.com", "photopea.com", "app.diagrams.net", "vscode.dev", "mail.proton.me", "tldraw.com"]

    private static func words(_ s: String) -> [String] {
        s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private static func isPlain(_ s: String) -> Bool {
        // Counts, versions and "14 messages, 3 unread" say nothing either.
        let t = s.replacingOccurrences(of: #"\([^)]*\d[^)]*\)|\bv?\d+(\.\d+)*\b"#, with: "", options: .regularExpression)
        let w = words(t).joined(separator: " ")
        if w.isEmpty { return s.range(of: #"\b[45]\d\d\b"#, options: .regularExpression) != nil && words(s).count == 1 }
        return plain.contains(w) || plainToo.contains(w) || mailFolders.contains(w)
            || s.range(of: #"^(welcome( back)?[!.]? )?(log|sign) ?in to \S+( \S+){0,3}$| wants to (use|send|access|show) "#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The title without the browser's own ending.
    static func pageTitle(_ title: String) -> String {
        title.replacingOccurrences(of: #" [-–—] (Google Chrome|Microsoft.? ?Edge|Mozilla Firefox|Brave|Arc|Opera|Vivaldi)( [-–—] .*)?$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    static func parts(_ title: String) -> [String] {
        title.replacingOccurrences(of: #"\s+[·|•–—\-:»]\s+|:\s+|｜"#, with: "\u{1}", options: .regularExpression)
            .split(separator: "\u{1}").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Is this part of the title the site's own name?
    static func isSite(_ part: String, host: String) -> Bool {
        let w = words(part), low = w.joined(separator: " "), squeezed = w.joined()
        guard !squeezed.isEmpty else { return false }
        if aliases.contains(where: { (host == $0.key || host.hasSuffix("." + $0.key)) && $0.value.contains(low) }) { return true }
        var labels = host.split(separator: ".").map(String.init)
        guard labels.count >= 2 else { return false }
        if labels.count >= 3, ["co", "com", "ac", "org", "gov", "edu"].contains(labels[labels.count - 2]) { labels.removeLast() }
        labels.removeLast()
        guard let main = labels.last?.replacingOccurrences(of: "-", with: "") else { return false }
        if squeezed == main || (labels.last.map { host.hasSuffix($0 + "." + String(part.lowercased().split(separator: ".").last ?? "")) } ?? false) && squeezed.hasPrefix(main) && w.count == 2 || squeezed == host.replacingOccurrences(of: ".", with: "") { return true }
        // "Google Classroom" at classroom.google.com, "Stanford University" at stanford.edu, "Supabase Docs".
        let extra: Set<String> = ["the", "university", "college", "docs", "documentation", "inc", "app", "web", "com", "org", "official", "dashboard"]
        let known = Set(labels.map { $0.replacingOccurrences(of: "-", with: "") })
        return w.contains(main) && w.allSatisfy { known.contains($0) || extra.contains($0) }
    }

    /// "Welcome to Xcode", "Blender Preferences", "Word Document Gallery": only the app and a plain word.
    private static func isAppWindow(_ part: String, app: String) -> Bool {
        let name = Set(words(app).filter { $0 != "us" }), extra: Set<String> = ["welcome", "to", "preferences", "settings", "workplace", "document", "gallery", "visual", "studio", "about", "new", "tab"]
        let w = words(part).filter { Int($0) == nil }
        return !name.isEmpty && w.contains { name.contains($0) } && w.allSatisfy { name.contains($0) || extra.contains($0) }
    }

    /// "Wikipedia, the free encyclopedia": the site's name and its slogan in one part.
    private static func siteWithSlogan(_ part: String, host: String) -> Bool {
        isSite(part, host: host) || part.split(whereSeparator: { ",，、،".contains($0) }).first.map { $0.count < part.count && isSite(String($0), host: host) } ?? false
    }

    /// A name that only repeats a site's own title isn't the name of your work, whoever came up with it.
    static func onlyRepeats(_ task: String, _ snap: ActivitySnapshot) -> Bool {
        guard WorkName.kind(snap) == nil, let t = ContextDetection.normalize(snap.windowTitle), isGeneric(title: t, url: snap.url, app: snap.appName) else { return false }
        func w(_ s: String) -> Set<String> { Set(words(s)) }
        return w(task).isSubset(of: w(t + " " + snap.appName))
    }

    /// True when the title says only which site or app you're in, so it can't be the name of your work.
    static func isGeneric(title: String, url: String?, app: String = "") -> Bool {
        let page = pageTitle(title)
        if isPlain(page) { return true }
        let all = parts(page).filter { $0.range(of: #"^\S+@\S+\.\w+$"#, options: .regularExpression) == nil }
        guard let url, let u = URL(string: url), u.scheme?.hasPrefix("http") == true, let full = u.host()?.lowercased() else {
            return all.allSatisfy { isPlain($0) || isAppWindow($0, app: app) }
        }
        let host = full.hasPrefix("www.") ? String(full.dropFirst(4)) : full
        // Your own work in progress lives at the root of its own address.
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".localhost") || host.hasSuffix(".github.io")
            || host.range(of: #"^[\d.]+$"#, options: .regularExpression) != nil { return false }
        let path = u.path().lowercased()
        // An open file, even one called "Home".
        if path.contains("/d/"), all.count > 1 { return false }
        func site(_ s: String) -> Bool { siteWithSlogan(s.replacingOccurrences(of: #"^\(\d+\) "#, with: "", options: .regularExpression), host: host) }
        let rest = all.filter { !site($0) && !isPlain($0) }
        if rest.isEmpty {
            // An article about the site itself, like Wikipedia's page on Wikipedia.
            return !(all.count > 1 && path.hasPrefix("/wiki/") && !path.contains(":") && !path.contains("main_page"))
        }
        // Mail lists put your own name in the title.
        if let first = all.first, let last = all.last, all.count == 3, isPlain(first), last.lowercased() == "outlook" { return true }
        guard let first = all.first, let last = all.last else { return false }
        let front = path.range(of: #"^(/[a-z]{2}([-_][a-z]{2})?){0,2}/?$|^/(index\.html?|home|international)$"#, options: .regularExpression) != nil
        if front, (u.fragment ?? "").isEmpty, (u.query() ?? "").isEmpty {
            if editors.contains(host) { return site(first) }
            if site(first) || site(last) { return true }
            // "Stream and listen to music online with SoundCloud"
            let main = host.split(separator: ".").dropLast().last.map(String.init) ?? host
            return words(page).contains(main)
        }
        // "Site · something" deeper in: a slogan, unless the address talks about it too or it's one item of yours.
        guard site(first), rest.count < all.count, all.dropFirst().filter({ !rest.contains($0) }).allSatisfy(site) else { return false }
        let hasID = path.split(separator: "/").contains { p in p.filter(\.isNumber).count >= 3 && p.count >= 8 }
        let slug = Set(words(path))
        let telling = rest.flatMap(words).filter { $0.count >= 4 }
        return !hasID && !telling.isEmpty && Set(telling).isDisjoint(with: slug) && rest.allSatisfy { words($0).count >= 3 }
    }
}
