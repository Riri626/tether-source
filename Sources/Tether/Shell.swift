import AppKit
import PDFKit
import UniformTypeIdentifiers

/// Commands. They normally run without a window (see Background); this is what they may be, and running one in Terminal
/// where you can see it, for when you ask for that or have to type something.
enum Shell {
    // MARK: What it may not do

    /// Why a command won't be typed at all. What you approve has to be exactly what runs, so nothing invisible.
    static func refusal(_ c: String) -> String? {
        if c.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "There's no command to run" }
        if c.count > 4000 { return "That command is too long to check" }
        let hidden = c.unicodeScalars.contains { s in
            s != "\n" && s != "\t" && [.control, .format, .privateUse, .surrogate, .unassigned, .lineSeparator, .paragraphSeparator].contains(s.properties.generalCategory)
        }
        return hidden ? "That command has hidden characters in it, so I won't run it" : nil
    }

    /// What to look out for, in plain words, for people who don't read commands.
    static func warning(_ c: String) -> String? {
        func has(_ p: String) -> Bool { c.range(of: p, options: [.regularExpression, .caseInsensitive]) != nil }
        var out: [String] = []
        if has(#"\b(curl|wget)\b[^|;]*\|\s*(sudo\s+)?\w*sh\b|sh\s+-c\s+["']?\$\((curl|wget)|<\(\s*(curl|wget)"#) { out.append("downloads something and runs it") }
        if has(#"\bsudo\b"#) { out.append("runs with full control of this Mac") }
        if has(#"\b(rm|rmdir|unlink|shred|trash)\b|\s-delete\b|git\s+(clean|reset\s+--hard)"#) { out.append("deletes files") }
        if has(#"\b(diskutil|dd|mkfs|csrutil|spctl|launchctl|nvram|chmod|chown|tccutil)\b|defaults\s+write"#) { out.append("changes how this Mac works") }
        if has(#"git\s+push|npm\s+publish|gh\s+(pr|release|repo)\s+create"#) { out.append("puts something online") }
        if out.isEmpty, has(#"[^0-9&>-]>\s*[^&>\s]|\b(mv|tee)\b|\bcp\b|sed\s+-i"#) { out.append("can overwrite files") }
        return out.isEmpty ? nil : "This " + out.joined(separator: " and ") + "."
    }

    /// Would wipe your home folder or a whole disk. Asks even when nothing else does.
    static func isDisaster(_ c: String) -> Bool {
        func has(_ p: String) -> Bool { c.range(of: p, options: [.regularExpression]) != nil }
        let home = NSRegularExpression.escapedPattern(for: NSHomeDirectory())
        return has(#"\brm\s+(-\S+\s+)*(-\w*[rR]\w*|--recursive)\s+(\S+\s+)*["']?(/|~|\$\{?HOME\}?|"# + home + #"|/(Users|System|Library|Applications))["']?/?(\*|\.)?["']?(\s|;|&|\||$)"#)
            || has(#"\bfind\s+["']?(/|~|\$\{?HOME\}?)["']?/?\s.*-delete\b"#)
            || has(#"\bdiskutil\s+(\w+\s+)*(erase\w*|zeroDisk|randomDisk|secureErase|deleteContainer|deleteVolume|partitionDisk)\b"#)
            || has(#"\bdd\b.*\bof=/dev/|\b(mkfs|newfs)(_\w+)?\b|>\s*/dev/r?disk"#)
    }

    private static let builtins: Set<String> = ["cd", "echo", "export", "alias", "source", "pwd", "history", "type", "which", "set", "unset", "exit", "jobs", "for", "if", "while", "test"]

    /// Whether it starts with something that can be run. "Run how big my Downloads folder is" doesn't.
    static func isCommand(_ c: String) -> Bool {
        guard let first = c.split(whereSeparator: \.isWhitespace).first.map(String.init), first.range(of: #"^[a-z0-9_./~-][\w.+/~-]*$"#, options: .regularExpression) != nil else { return false }
        if builtins.contains(first) { return true }
        if first.contains("/") { return FileManager.default.isExecutableFile(atPath: (first as NSString).expandingTildeInPath) }
        let folders = ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/usr/local/bin", "/opt/homebrew/bin", NSHomeDirectory() + "/.local/bin"]
        return folders.contains { FileManager.default.isExecutableFile(atPath: $0 + "/" + first) }
    }

    /// A path as one word of a command.
    static func word(_ s: String) -> String { s.range(of: #"^[\w./~+-]+$"#, options: .regularExpression) != nil ? s : "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    // MARK: Running

    enum End: Equatable { case finished, running, password, problem(String) }
    struct Result: Equatable { var text: String; var end: End }

    /// Tether's own window, used again for the next command so `cd` still counts.
    @MainActor private static var window: Int?

    private static let app = "application id \"com.apple.Terminal\""

    static func quoted(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }

    /// Asks Terminal something. The first time, macOS asks whether Tether may.
    private static func ask(_ source: String, seconds: Int = 5) async -> (text: String?, error: Int) {
        await withCheckedContinuation { c in
            Browser.queue.async {
                var e: NSDictionary?
                let r = NSAppleScript(source: "with timeout of \(seconds) seconds\n\(source)\nend timeout")?.executeAndReturnError(&e)
                c.resume(returning: (e == nil ? r?.stringValue : nil, e?[NSAppleScript.errorNumber] as? Int ?? 0))
            }
        }
    }

    private static func look(_ id: Int) async -> (busy: Bool, text: String)? {
        guard let s = await ask("tell \(app)\nif not (exists window id \(id)) then return \"gone\"\nset t to selected tab of window id \(id)\nreturn ((busy of t) as text) & linefeed & (history of t)\nend tell").text, s != "gone" else { return nil }
        let i = s.firstIndex(of: "\n") ?? s.endIndex
        return (s[..<i] == "true", String(s[i...].dropFirst()))
    }

    @MainActor static func run(_ command: String, wait: Double = 60) async -> Result {
        if let why = refusal(command) { return Result(text: "", end: .problem(why + ".")) }
        var before = ""
        if let w = window {
            if let now = await look(w) {
                if now.busy { return Result(text: "", end: .problem("The last command is still running in Tether's Terminal window.")) }
                before = now.text
            } else { window = nil }
        }
        let typed = quoted(command)
        let script: String
        if let w = window {
            script = "tell \(app)\ndo script \(typed) in window id \(w)\nset index of window id \(w) to 1\nactivate\nreturn \"\(w)\"\nend tell"
        } else {
            // Opening Terminal already makes a window; a second one would only be in the way.
            script = """
                set wasOpen to \(app) is running
                tell \(app)
                if wasOpen then
                do script \(typed)
                else
                activate
                repeat 50 times
                if (count of windows) > 0 then exit repeat
                delay 0.1
                end repeat
                if (count of windows) is 0 then
                do script \(typed)
                else
                do script \(typed) in window 1
                end if
                end if
                activate
                return (id of front window) as text
                end tell
                """
        }
        // Long enough to answer macOS's own question the first time.
        let r = await ask(script, seconds: 60)
        guard let id = r.text.flatMap(Int.init) else {
            Log.error("[terminal] couldn't run a command (\(r.error))")
            return Result(text: "", end: .problem(r.error == -1743 ? "Tether isn't allowed to use Terminal. Turn it on in System Settings › Privacy & Security › Automation." : "Terminal didn't answer."))
        }
        window = id
        return await watch(id, before: before, wait: wait)
    }

    /// Waits for the command to end, and gives back what it printed.
    @MainActor private static func watch(_ id: Int, before: String, wait: Double) async -> Result {
        let start = Date()
        var last = "", still = 0
        while true {
            try? await Task.sleep(for: .milliseconds(250))
            guard let now = await look(id) else { return Result(text: tidy(last, after: before), end: .problem("The Terminal window was closed.")) }
            if Task.isCancelled {
                // Stop means stop: Control-C, as you'd press it.
                if now.busy { _ = await ask("tell \(app) to do script (ASCII character 3) in window id \(id)") }
                return Result(text: tidy(now.text, after: before), end: .finished)
            }
            still = now.text == last ? still + 1 : 0
            last = now.text
            let new = tidy(last, after: before)
            if now.busy, still >= 2, asksForPassword(new) { return Result(text: new, end: .password) }
            if !now.busy, still >= 2, !new.isEmpty, Date().timeIntervalSince(start) > 0.7 { return Result(text: new, end: .finished) }
            if Date().timeIntervalSince(start) > wait { return Result(text: new, end: .running) }
        }
    }

    /// What Tether's window shows now.
    @MainActor static func read() async -> Result {
        guard let w = window, let now = await look(w) else { return Result(text: "", end: .problem("Tether has no Terminal window open.")) }
        let t = tidy(now.text, after: "")
        return Result(text: t, end: !now.busy ? .finished : asksForPassword(t) ? .password : .running)
    }

    static func asksForPassword(_ s: String) -> Bool { s.range(of: #"(password|passphrase|passcode)[^\n]*:\s*$"#, options: [.regularExpression, .caseInsensitive]) != nil }

    /// Only what's new, and of something very long the start and the end.
    static func tidy(_ now: String, after before: String, most: Int = 8000) -> String {
        let old = before.trimmingCharacters(in: .whitespacesAndNewlines)
        var t = now
        if !old.isEmpty, let r = now.range(of: old, options: .anchored) ?? now.range(of: old) { t = String(now[r.upperBound...]) }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count <= most ? t : t.prefix(most * 3 / 8) + "\n… (\(t.count - most) letters left out) …\n" + t.suffix(most * 5 / 8)
    }
}

/// Your documents, by name, from Spotlight.
enum Files {
    private static let kinds: Set<String> = [
        "pdf", "txt", "md", "rtf", "rtfd", "doc", "docx", "odt", "pages", "xls", "xlsx", "csv", "tsv", "numbers", "ods", "ppt", "pptx", "key", "odp", "epub",
        "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "tif", "bmp", "mp3", "m4a", "wav", "aiff", "flac", "mp4", "mov", "m4v", "stl", "3mf", "step", "stp", "dxf",
    ]

    /// Something to look at, not something that runs. Everything else asks first.
    static func isDocument(_ u: URL) -> Bool {
        let real = u.resolvingSymlinksInPath()
        var folder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: real.path, isDirectory: &folder) else { return false }
        if folder.boolValue, real.pathExtension.isEmpty { return true }
        return kinds.contains(real.pathExtension.lowercased())
    }

    /// Settings, keys and other things apps keep for themselves.
    static func isPrivate(_ u: URL) -> Bool {
        let real = u.resolvingSymlinksInPath().path, home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        guard real.hasPrefix(home + "/") else { return true }
        let parts = real.dropFirst(home.count + 1).split(separator: "/")
        return parts.first == "Library" || parts.contains { $0.hasPrefix(".") }
    }

    static func query(_ name: String) -> String? {
        let words = MemoryGate.tokens(name).filter { !["the", "my", "a", "file", "document", "folder"].contains($0) }
        return words.isEmpty ? nil : words.prefix(6).map { "kMDItemFSName == \"*\($0)*\"cd" }.joined(separator: " && ")
    }

    /// Best first: the ones you used last.
    static func find(_ name: String, most: Int = 10) async -> [URL] {
        guard let q = query(name) else { return [] }
        let out = await Assistant.output("/usr/bin/mdfind", ["-onlyin", NSHomeDirectory(), q], within: 5).text
        let skip = ["/node_modules/", ".app/", "/build/", "/DerivedData/", ".photoslibrary/"]
        let found = out.split(separator: "\n").prefix(400).map { URL(fileURLWithPath: String($0)) }.filter { u in !isPrivate(u) && !skip.contains { u.path.contains($0) } }
        func used(_ u: URL) -> Date {
            let v = try? u.resourceValues(forKeys: [.contentAccessDateKey, .contentModificationDateKey])
            return max(v?.contentAccessDate ?? .distantPast, v?.contentModificationDate ?? .distantPast)
        }
        let dated = found.map { (url: $0, doc: isDocument($0), used: used($0)) }
        return dated.sorted { a, b in a.doc != b.doc ? a.doc : a.used > b.used }.prefix(most).map(\.url)
    }

    /// The document you mean by "my lab report", if there is one.
    static func best(_ name: String) async -> URL? { await find(name, most: 1).first.flatMap { isDocument($0) ? $0 : nil } }

    /// The words in a document.
    static func text(of u: URL) -> String? {
        let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size < 50_000_000 else { return nil }
        switch u.pathExtension.lowercased() {
        case "pdf": return PDFDocument(url: u)?.string
        case "docx", "doc", "rtf", "rtfd", "odt": return try? NSAttributedString(url: u, options: [:], documentAttributes: nil).string
        default: return (try? String(contentsOf: u, encoding: .utf8)) ?? (try? String(contentsOf: u, encoding: .isoLatin1)).flatMap { $0.contains("\0") ? nil : $0 }
        }
    }
}
