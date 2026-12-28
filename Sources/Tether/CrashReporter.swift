import Foundation

/// Sends Tether's crash reports to the developer. macOS writes one `Tether-<date>.ips` file per crash in
/// ~/Library/Logs/DiagnosticReports; at launch Tether sends any new ones, cut down to what explains the
/// crash: versions, Mac model, the exception and the crashed thread's stack. No logs, screen text, messages,
/// names or file paths go with it. Only the public build sends; `--crashtest` sends the newest one marked as a test.
enum CrashReporter {
    /// Tether's own site, from Info.plist, so the address is written down once.
    static let endpoint = (Bundle.main.object(forInfoDictionaryKey: "TetherSite") as? String).flatMap(URL.init(string:))?.appending(path: "crash")
    private static let sinceKey = "crashReportsSentUpTo"

    static func sendNewReports() {
        let enabled = true
        let test = CommandLine.arguments.contains("--crashtest")
        guard enabled || test else { return }

        Task.detached(priority: .background) {
            let defaults = UserDefaults.standard
            let since = defaults.object(forKey: sinceKey) as? Date ?? .distantPast
            if !test, since == .distantPast {
                // First launch: only crashes from now on, not ones from before Tether was set up.
                defaults.set(Date(), forKey: sinceKey)
                return
            }
            let files = test ? Array(crashFiles().reversed()) : crashFiles().filter { $0.date > since }
            var sent = 0
            for file in files where sent < (test ? 1 : 5) {
                guard let report = summarize(file.url, test: test) else { continue }
                sent += 1
                if await post(report) {
                    Log.info("[crash] sent report for \(file.url.lastPathComponent)\(test ? " (test)" : "")")
                    if !test { defaults.set(max(file.date, since), forKey: sinceKey) }
                } else {
                    Log.info("[crash] couldn't send \(file.url.lastPathComponent); will retry next launch")
                    break
                }
            }
        }
    }

    private static func crashFiles() -> [(url: URL, date: Date)] {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/DiagnosticReports")
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return urls
            .filter { $0.lastPathComponent.hasPrefix("Tether-") && $0.pathExtension == "ips" }
            .compactMap { url in
                let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                return date.map { (url, $0) }
            }
            .sorted { $0.date < $1.date }
    }

    /// The .ips file is a one-line JSON header followed by a JSON body.
    static func summarize(_ url: URL, test: Bool) -> Data? {
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let newline = text.firstIndex(of: "\n"),
              let header = try? JSONSerialization.jsonObject(with: Data(text[..<newline].utf8)) as? [String: Any],
              header["bundleID"] as? String == Bundle.main.bundleIdentifier,
              header["bug_type"] as? String == "309",   // a crash (not a hang or a memory report)
              let body = try? JSONSerialization.jsonObject(with: Data(text[text.index(after: newline)...].utf8)) as? [String: Any]
        else { return nil }

        let images = (body["usedImages"] as? [[String: Any]]) ?? []
        func frames(_ list: [[String: Any]]?) -> [String] {
            (list ?? []).prefix(60).map { f in
                let image = (f["imageIndex"] as? Int).flatMap { $0 < images.count ? images[$0]["name"] as? String : nil } ?? "?"
                let symbol = f["symbol"] as? String ?? "0x" + String((f["imageOffset"] as? Int) ?? 0, radix: 16)
                return "\(image)  \(symbol) + \(f["symbolLocation"] as? Int ?? 0)"
            }
        }
        let threads = (body["threads"] as? [[String: Any]]) ?? []
        let faulting = body["faultingThread"] as? Int ?? 0
        let crashed = faulting < threads.count ? threads[faulting] : [:]

        var crash: [String: Any] = [
            "exception": body["exception"] ?? NSNull(),
            "termination": body["termination"] ?? NSNull(),
            "crashed_thread": faulting,
            "crashed_thread_queue": crashed["queue"] ?? NSNull(),
            "stack": frames(crashed["frames"] as? [[String: Any]]),
        ]
        if let asi = body["asi"] { crash["app_info"] = asi }   // e.g. a Swift "Fatal error: …" message
        if let last = body["lastExceptionBacktrace"] as? [[String: Any]] { crash["exception_stack"] = frames(last) }

        let report: [String: Any] = [
            "app_version": header["app_version"] as? String ?? "?",
            "build": header["build_version"] as? String ?? "?",
            "os_version": header["os_version"] as? String ?? "?",
            "model": body["modelCode"] as? String ?? "?",
            "crashed_at": header["timestamp"] as? String ?? "?",
            "uptime_s": body["uptime"] ?? NSNull(),
            "test": test,
            "crash": crash,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else { return nil }
        return Data(redact(String(decoding: data, as: UTF8.self)).utf8)
    }

    /// Strips anything that could name the person: home folder paths and their account and full names.
    static func redact(_ s: String) -> String {
        var out = s.replacingOccurrences(of: #"/Users/[^/"\\ ]+"#, with: "/Users/~", options: .regularExpression)
        for name in [NSFullUserName(), NSUserName()] where name.count >= 3 {
            out = out.replacingOccurrences(of: name, with: "~", options: .caseInsensitive)
        }
        return out
    }

    private static func post(_ body: Data) async -> Bool {
        guard let endpoint else { return false }
        var req = URLRequest(url: endpoint, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        guard let (_, response) = try? await URLSession.shared.data(for: req) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }
}
