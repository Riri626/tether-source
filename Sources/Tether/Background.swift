import Foundation

/// Commands without a window: each one runs in a zsh of its own in the background, and what it prints comes back here.
/// The folder carries over to the next command, as it would in Terminal.
@MainActor
enum Background {
    /// What it printed, kept to the start and the end if there's a lot.
    private final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private var head = Data(), tail = Data(), over = false
        private static let most = 120_000
        func add(_ d: Data) {
            lock.withLock {
                let room = Self.most - head.count
                head.append(d.prefix(max(0, room)))
                if d.count > room { tail.append(d.dropFirst(max(0, room))) }
                if tail.count > Self.most * 2 { tail = Data(tail.suffix(Self.most)); over = true }
            }
        }
        func close() { lock.withLock { closed = true } }
        private var closed = false
        var isClosed: Bool { lock.withLock { closed } }
        var text: String {
            let s = lock.withLock { String(decoding: head, as: UTF8.self) + (over ? "\n…\n" : "") + String(decoding: tail, as: UTF8.self) }
            // Colors and cursor moves mean nothing here.
            return s.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]|\u{1B}\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)|\u{1B}[@-Z=>]", with: "", options: .regularExpression)
                .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "[^\n]*\r(?=[^\n])", with: "", options: .regularExpression)
        }
    }

    private final class Job {
        let command: String, process = Process(), output = Output(), folderFile: URL
        init(_ c: String) { command = c; folderFile = FileManager.default.temporaryDirectory.appending(path: "tether-folder-\(UUID().uuidString)") }
        func stop() {
            guard process.isRunning else { return }
            let id = process.processIdentifier
            // Also what the command itself started.
            let group = getpgid(id) == id ? -id : id
            kill(group, SIGINT)
            // Things started with & don't listen to that, and may outlive the command itself.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.8) { [process] in if group < 0 || process.isRunning { kill(group, SIGKILL) } }
        }
    }

    private static var jobs: [Job] = []
    private(set) static var folder = NSHomeDirectory()

    /// Tether may read your Messages if you let it; a command it runs may not. The same goes for Mail, Safari and Notes,
    /// and for steering other apps' buttons, which has rules of its own.
    static let limits: String = {
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        let places = ["Messages", "Mail", "Safari", "Cookies", "Calendars", "HomeKit", "Application Support/AddressBook", "Application Support/com.apple.TCC", "Application Support/Tether",
                      "Containers/com.apple.Safari", "Containers/com.apple.mail", "Containers/com.apple.MobileSMS", "Containers/com.apple.Notes",
                      "Group Containers/group.com.apple.notes", "Group Containers/group.com.apple.calendar"]
        return """
            (version 1)
            (allow default)
            (deny file-read* file-write* \(places.map { "(subpath \"\(home)/Library/\($0)\")" }.joined(separator: " ")))
            (deny appleevent-send (appleevent-destination "com.apple.systemevents") (appleevent-destination "com.apple.Terminal"))
            (allow process-exec (literal "/bin/ps") (literal "/usr/bin/top") (with no-sandbox))
            """
    }()

    static func run(_ command: String, wait: Double = 60) async -> Shell.Result {
        if let why = Shell.refusal(command) { return .init(text: "", end: .problem(why + ".")) }
        jobs.removeAll { !$0.process.isRunning }
        let job = Job(command), p = job.process, pipe = Pipe(), output = job.output
        if !FileManager.default.fileExists(atPath: folder) { folder = NSHomeDirectory() }
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        p.arguments = ["-p", limits, "/bin/zsh", "-lc", #"trap 'pwd -P > "$TETHER_FOLDER"' EXIT; eval "$1""#, "zsh", command]
        // Without keys left over from wherever Tether was started.
        var e = Assistant.environment(for: NSHomeDirectory() + "/.local/bin/claude")
        e.merge(["TERM": "dumb", "NO_COLOR": "1", "PAGER": "cat", "GIT_PAGER": "cat", "GIT_TERMINAL_PROMPT": "0", "TETHER_FOLDER": job.folderFile.path]) { $1 }
        p.environment = e
        p.currentDirectoryURL = URL(fileURLWithPath: folder)
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; output.close() } else { output.add(d) }
        }
        do { try p.run() } catch {
            Log.error("[terminal] a background command didn't start: \(error)")
            return .init(text: "", end: .problem("The command didn't start."))
        }
        jobs.append(job)
        return await watch(job, wait: wait)
    }

    private static func watch(_ job: Job, wait: Double) async -> Shell.Result {
        let start = Date()
        while job.process.isRunning {
            if Task.isCancelled { job.stop(); return .init(text: text(job), end: .finished) }
            if Date().timeIntervalSince(start) > wait { return .init(text: text(job), end: .running) }
            try? await Task.sleep(for: .milliseconds(40))
        }
        // The last words may still be on their way. Something left running in the background can keep the line open.
        for _ in 0..<10 where !job.output.isClosed { try? await Task.sleep(for: .milliseconds(20)) }
        if let f = try? String(contentsOf: job.folderFile, encoding: .utf8).trimmingCharacters(in: .newlines), !f.isEmpty { folder = f }
        try? FileManager.default.removeItem(at: job.folderFile)
        let code = job.process.terminationStatus, said = text(job)
        return .init(text: code == 0 ? said : said + (said.isEmpty ? "" : "\n") + "(It ended with error \(code).)", end: .finished)
    }

    private static func text(_ job: Job) -> String { Shell.tidy(job.output.text, after: "") }

    static var isBusy: Bool { jobs.contains { $0.process.isRunning } }

    /// How the newest command is doing, waiting a little if it's still busy.
    static func read(wait: Double = 25) async -> Shell.Result? {
        guard let job = jobs.last else { return nil }
        return await watch(job, wait: wait)
    }

    static func stopAll() { jobs.forEach { $0.stop() } }
    /// When Tether quits there's no time to ask nicely.
    static func quit() { for j in jobs where j.process.isRunning { let id = j.process.processIdentifier; kill(getpgid(id) == id ? -id : id, SIGTERM) } }
}
