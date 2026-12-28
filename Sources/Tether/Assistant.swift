import AppKit
import Security
import SwiftUI

/// Answers and longer jobs. Off until you connect it: Tether then runs your own copy of Claude Code, made by Anthropic,
/// signed in with your own account. You sign in on Anthropic's page; Tether never sees a password, key or token.
/// Everything it does on the Mac goes through Tether's own rules and questions (see AssistantTools).
@MainActor
final class Assistant: ObservableObject {
    enum State: Equatable {
        case off, checking, missing, old, signedOut, signingIn
        case ready(String)              // the kind of account, for showing
        case problem(String)
    }

    @Published private(set) var state = State.off
    @Published private(set) var isOn = UserDefaults.standard.bool(forKey: "assistantOn") {
        didSet { UserDefaults.standard.set(isOn, forKey: "assistantOn") }
    }
    private(set) var path: String?
    private var signing: Process?
    var onOff: (() -> Void)?

    var isReady: Bool { if isOn, case .ready = state { true } else { false } }

    static let installPage = URL(string: "https://code.claude.com/docs/en/setup")!
    /// Anthropic's own install line, from that page.
    static let installCommand = "curl -fsSL https://claude.ai/install.sh | bash"
    /// Before this version the connection Tether uses hasn't been tried.
    nonisolated static let oldest = [2, 1, 300]

    func start() { if isOn { check() } }

    /// For drawing the row (--viewshot).
    func pretend(_ s: State) { state = s }

    func connect() { isOn = true; check() }

    /// Tether stops using it. Your sign-in in Claude Code itself is left alone.
    func disconnect() {
        cancelSignIn()
        isOn = false
        state = .off
        onOff?()
    }

    func check() {
        guard isOn, state != .signingIn else { return }
        if !isReady { state = .checking }
        Task { [weak self] in
            let found = await Self.look()
            guard let self, isOn, state != .signingIn else { return }
            path = found.path
            state = found.state
            Log.info("[assistant] \(found.path == nil ? "not found" : Self.name(found.state))")
        }
    }

    enum Way { case account, console, other }

    /// Opens Anthropic's sign-in page in your browser and waits for it to finish.
    func signIn(_ way: Way) {
        guard let path, state != .signingIn else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["auth", "login", way == .console ? "--console" : "--claudeai"]
        p.environment = Self.environment(for: path)
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in
                guard let self, signing != nil else { return }
                signing = nil
                state = .checking
                check()
            } }
        }
        do { try p.run(); signing = p; state = .signingIn } catch { state = .problem("The sign-in didn't start.") }
    }

    func cancelSignIn() {
        guard let p = signing else { return }
        signing = nil
        p.terminate()
        state = .signedOut
    }

    /// An answer came back saying the sign-in has ended. Asks Claude Code whether that's so, and says if it is.
    func reallySignedOut() async -> Bool {
        guard let path else { return true }
        let now = Self.read(status: await Self.output(path, ["auth", "status", "--json"], within: 15).text)
        if case .ready = now { return false }
        if isOn, state != .signingIn { state = .signedOut }
        return true
    }

    // MARK: Finding it

    private static func name(_ s: State) -> String {
        switch s {
        case .ready(let plan): "ready (\(plan))"
        case .old: "too old"
        case .signedOut: "signed out"
        case .problem(let p): p
        default: "\(s)"
        }
    }

    nonisolated static func places(home: String = NSHomeDirectory()) -> [String] {
        var out = [home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", home + "/.claude/local/claude",
                   home + "/.volta/bin/claude", home + "/.bun/bin/claude", home + "/.npm-global/bin/claude"]
        let nvm = home + "/.nvm/versions/node"
        let versions = ((try? FileManager.default.contentsOfDirectory(atPath: nvm)) ?? []).sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        out += versions.map { "\(nvm)/\($0)/bin/claude" }
        return out
    }

    nonisolated private static func look() async -> (path: String?, state: State) {
        var tooOld = false, fake = false
        for p in places() where FileManager.default.isExecutableFile(atPath: p) {
            guard isGenuine(p) else { fake = true; continue }
            let version = await output(p, ["--version"], within: 10)
            guard newEnough(version.text) else { tooOld = true; continue }
            let s = await output(p, ["auth", "status", "--json"], within: 15)
            return (p, read(status: s.text))
        }
        if fake, !tooOld { return (nil, .problem("The copy of Claude Code here isn't signed by Anthropic, so Tether won't run it.")) }
        return (nil, tooOld ? .old : .missing)
    }

    nonisolated static func newEnough(_ text: String) -> Bool {
        let n = text.split(whereSeparator: { !$0.isNumber && $0 != "." }).first?.split(separator: ".").compactMap { Int($0) } ?? []
        guard n.count == 3 else { return false }
        return !n.lexicographicallyPrecedes(oldest)
    }

    /// Only whether you're signed in and with what kind of account. The email and organization in there are not kept.
    nonisolated static func read(status text: String) -> State {
        guard let d = text.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return .problem("Claude Code didn't answer.") }
        guard j["loggedIn"] as? Bool == true else { return .signedOut }
        if let plan = j["subscriptionType"] as? String, !plan.isEmpty { return .ready("Claude " + plan.prefix(1).uppercased() + plan.dropFirst()) }
        return .ready(j["authMethod"] as? String == "claude.ai" ? "Claude account" : "Anthropic Console or company account")
    }

    /// Signed by Anthropic, checked every time, so nothing else that happens to be called "claude" is ever run.
    nonisolated static func isGenuine(_ path: String) -> Bool {
        var code: SecStaticCode?, rule: SecRequirement?
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath() as CFURL
        let want = "anchor apple generic and identifier \"com.anthropic.claude-code\" and certificate leaf[subject.OU] = \"Q6L2SF6YDW\""
        guard SecStaticCodeCreateWithPath(real, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(want as CFString, [], &rule) == errSecSuccess, let rule else { return false }
        // macOS itself checks every page of a signed program as it runs, so the whole file needn't be read here.
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSBasicValidateOnly), rule) == errSecSuccess
    }

    nonisolated static func environment(for path: String, from outside: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var e = outside
        e["PATH"] = [URL(fileURLWithPath: path).deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"].joined(separator: ":")
        // It updates when you use it yourself, not in the middle of a sentence to Tether.
        e["DISABLE_AUTOUPDATER"] = "1"
        // Keys and addresses left by a terminal or another Claude Code session would be used instead of the account you
        // signed in with, and could send your questions somewhere other than Anthropic.
        for k in e.keys where k.hasPrefix("ANTHROPIC_") || k.hasPrefix("CLAUDE") { e[k] = nil }
        return e
    }

    /// Runs a short command and returns what it printed.
    nonisolated static func output(_ path: String, _ args: [String], within limit: TimeInterval) async -> (text: String, code: Int32) {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process(), out = Pipe()
                p.executableURL = URL(fileURLWithPath: path)
                p.arguments = args
                p.environment = environment(for: path)
                p.standardInput = FileHandle.nullDevice
                p.standardOutput = out
                p.standardError = FileHandle.nullDevice
                do { try p.run() } catch { return c.resume(returning: ("", -1)) }
                let killer = DispatchWorkItem { p.terminate() }
                DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: killer)
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                killer.cancel()
                c.resume(returning: (String(decoding: data, as: UTF8.self), p.terminationStatus))
            }
        }
    }
}

/// What a tool gives back: words, and a picture if there is one.
struct ToolAnswer {
    var text: String
    var jpeg: Data?
    var failed = false
    init(_ text: String, jpeg: Data? = nil, failed: Bool = false) { self.text = text; self.jpeg = jpeg; self.failed = failed }
}

/// One conversation with Claude Code, over a private pipe. Nothing listens on the network or on a file, so no other
/// app can reach Tether's tools. Nothing is saved: when the conversation ends it's gone.
@MainActor
final class AssistantTalk {
    struct Problem: Error { let words: String; var signedOut = false; var raw = "" }

    /// The words so far of the part being written now.
    var onText: ((String) -> Void)?
    /// What it's doing, e.g. searching the web.
    var onStep: ((String) -> Void)?
    /// Text from outside that it has been shown (web results, windows).
    var onSeen: ((String) -> Void)?
    var onTool: ((_ name: String, _ args: [String: Any]) async -> ToolAnswer)?
    /// Whether it may read this page.
    var onFetch: ((URL) async -> Bool)?

    private let process = Process()
    private let input = Pipe()
    private var waiting: CheckedContinuation<String, Error>?
    /// A turn has started and its end hasn't come back yet, also after Stop.
    private var turnOpen = false
    private var text = "", said = ""
    private var tools: Task<Void, Never>?
    private var number = 0
    private(set) var isOver = false
    private(set) var lastUsed = Date()
    private let errors = Tail()

    private final class Tail: @unchecked Sendable {
        private let lock = NSLock(); private var s = ""
        func add(_ d: Data) { lock.withLock { s = String((s + String(decoding: d, as: UTF8.self)).suffix(600)) } }
        var text: String { lock.withLock { s } }
    }

    static func arguments(prompt: String) -> [String] {
        ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
         // Only looking things up on the web is built in. Its own file and command tools are off, so the one way to
         // run anything is Tether's Terminal window, where you see and approve each command.
         "--tools", "WebSearch,WebFetch", "--allowedTools", "WebSearch,mcp__tether", "--permission-prompt-tool", "stdio",
         "--mcp-config", #"{"mcpServers":{"tether":{"type":"sdk","name":"tether"}}}"#, "--strict-mcp-config",
         // None of your own Claude Code settings, hooks, plugins or notes, and nothing kept afterwards.
         "--setting-sources", "", "--disable-slash-commands", "--no-chrome", "--no-session-persistence",
         "--effort", "low", "--system-prompt", prompt]
    }

    init(path: String, prompt: String) throws {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Tether/Empty")
        OnlyYou.folder(folder)
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = Self.arguments(prompt: prompt)
        process.environment = Assistant.environment(for: path)
        process.currentDirectoryURL = folder
        let out = Pipe(), err = Pipe(), errors = errors
        process.standardInput = input
        process.standardOutput = out
        process.standardError = err
        err.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { errors.add(d) }
        }
        try process.run()
        let reader = out.fileHandleForReading
        Thread.detachNewThread { [weak self] in
            var rest = Data()
            while true {
                let d = reader.availableData
                if d.isEmpty { break }
                rest.append(d)
                while let end = rest.firstIndex(of: 10) {
                    let line = rest[rest.startIndex..<end]
                    rest = Data(rest[rest.index(after: end)...])
                    guard let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                    nonisolated(unsafe) let message = j
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.got(message) } }
                }
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended() } }
        }
        send(["type": "control_request", "request_id": "start", "request": ["subtype": "initialize"]])
    }

    /// Says something and waits for the whole answer.
    func ask(_ words: String) async throws -> String {
        lastUsed = Date()
        // After Stop, the old answer has to end first, or its end would be taken for this one's.
        let start = Date()
        while turnOpen, !isOver, Date().timeIntervalSince(start) < 4 { try await Task.sleep(for: .milliseconds(30)) }
        if turnOpen { close() }
        guard !isOver else { throw Problem(words: "The conversation ended. Ask again.") }
        text = ""; said = ""
        turnOpen = true
        send(["type": "user", "message": ["role": "user", "content": words]])
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                if Task.isCancelled { interrupt(); return c.resume(throwing: CancellationError()) }
                waiting = c
            }
        } onCancel: { Task { @MainActor in self.interrupt() } }
    }

    private func interrupt() {
        guard turnOpen else { return }
        tools?.cancel()
        number += 1
        send(["type": "control_request", "request_id": "stop\(number)", "request": ["subtype": "interrupt"]])
        waiting?.resume(throwing: CancellationError())
        waiting = nil
    }

    func close() {
        guard !isOver else { return }
        isOver = true
        tools?.cancel()
        try? input.fileHandleForWriting.close()
        process.terminate()
        waiting?.resume(throwing: CancellationError())
        waiting = nil
    }

    private func ended() {
        guard !isOver else { return }
        isOver = true
        tools?.cancel()
        Log.error("[assistant] ended by itself: \(errors.text.suffix(300))")
        waiting?.resume(throwing: Problem(words: "Claude Code stopped. Try again, and if it keeps happening, update it."))
        waiting = nil
    }

    private func send(_ j: [String: Any]) {
        guard !isOver, var d = try? JSONSerialization.data(withJSONObject: j) else { return }
        d.append(10)
        do { try input.fileHandleForWriting.write(contentsOf: d) } catch { Log.error("[assistant] couldn't send: \(error)") }
    }

    private func got(_ j: [String: Any]) {
        guard !isOver else { return }
        lastUsed = Date()
        switch j["type"] as? String {
        case "stream_event":
            guard waiting != nil, let e = j["event"] as? [String: Any] else { return }
            if e["type"] as? String == "content_block_start", let b = e["content_block"] as? [String: Any], b["type"] as? String == "text" { text = "" }
            if let delta = e["delta"] as? [String: Any], let t = delta["text"] as? String { text += t; onText?(text) }
        case "assistant":
            for b in Self.blocks(j) {
                switch b["type"] as? String {
                case "text": if let t = b["text"] as? String { said = t }
                case "tool_use": if waiting != nil { onStep?(Self.step(b["name"] as? String ?? "", b["input"] as? [String: Any] ?? [:])) }
                default: break
                }
            }
        case "user":
            for b in Self.blocks(j) where b["type"] as? String == "tool_result" { onSeen?(Self.words(in: b["content"])) }
        case "result":
            turnOpen = false
            let final = j["result"] as? String ?? said
            guard let w = waiting else { return }
            waiting = nil
            if j["is_error"] as? Bool == true { w.resume(throwing: Self.problem(final)) } else { w.resume(returning: final.isEmpty ? said : final) }
        case "control_request": request(j)
        default: break
        }
    }

    private static func blocks(_ j: [String: Any]) -> [[String: Any]] { (j["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? [] }

    nonisolated static func words(in content: Any?) -> String {
        if let s = content as? String { return s }
        return (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    static func step(_ name: String, _ input: [String: Any]) -> String {
        switch name {
        case "WebSearch": "Searching the web for “\((input["query"] as? String ?? "").prefix(70))”"
        case "WebFetch": "Reading \((input["url"] as? String).flatMap { URL(string: $0) }.flatMap { Place.host($0) } ?? "a page")"
        default: AssistantTools.step(name.replacingOccurrences(of: "mcp__tether__", with: ""), input)
        }
    }

    static func problem(_ text: String) -> Problem {
        let t = text.lowercased()
        if t.contains("/login") || t.contains("authentication") || t.contains("api key") || t.contains("oauth") {
            return Problem(words: "Your Claude sign-in has ended. Sign in again in Tether's Settings.", signedOut: true, raw: String(text.prefix(240)))
        }
        if t.contains("limit") { return Problem(words: "You've reached your Claude account's limit for now. " + String(text.prefix(160))) }
        return Problem(words: text.isEmpty ? "Claude didn't answer. Try again." : String(text.prefix(240)))
    }

    // MARK: Its questions to Tether

    private func reply(_ id: Any?, _ r: [String: Any]) {
        send(["type": "control_response", "response": ["subtype": "success", "request_id": id ?? "", "response": r]])
    }

    private func request(_ j: [String: Any]) {
        let id = j["request_id"]
        guard let r = j["request"] as? [String: Any] else { return }
        switch r["subtype"] as? String {
        case "mcp_message":
            guard let m = r["message"] as? [String: Any] else { return }
            func answer(_ result: [String: Any]) {
                var out: [String: Any] = ["jsonrpc": "2.0", "result": result]
                if let n = m["id"] { out["id"] = n }
                reply(id, ["mcp_response": out])
            }
            let params = m["params"] as? [String: Any] ?? [:]
            switch m["method"] as? String {
            case "initialize":
                answer(["protocolVersion": params["protocolVersion"] ?? "2025-06-18", "capabilities": ["tools": [:] as [String: Any]], "serverInfo": ["name": "tether", "version": "1"]])
            case "tools/list": answer(["tools": AssistantTools.list])
            case "tools/call":
                let name = params["name"] as? String ?? "", args = params["arguments"] as? [String: Any] ?? [:]
                inTurn { [weak self] in
                    // After Stop nothing more is done, also what it had already asked for.
                    let a = self?.waiting == nil ? ToolAnswer("The user stopped this.", failed: true) : await self?.onTool?(name, args) ?? ToolAnswer("Tether is closing.", failed: true)
                    var content: [[String: Any]] = [["type": "text", "text": a.text]]
                    if let d = a.jpeg { content.append(["type": "image", "data": d.base64EncodedString(), "mimeType": "image/jpeg"]) }
                    answer(["content": content, "isError": a.failed])
                }
            default: answer([:])
            }
        case "can_use_tool":
            let input = r["input"] as? [String: Any] ?? [:]
            guard r["tool_name"] as? String == "WebFetch", let s = input["url"] as? String, let u = URL(string: s) else {
                return reply(id, ["behavior": "deny", "message": "Tether doesn't allow that tool."])
            }
            inTurn { [weak self] in
                let ok = self?.waiting == nil ? false : await self?.onFetch?(u) ?? false
                self?.reply(id, ok ? ["behavior": "allow", "updatedInput": input] : ["behavior": "deny", "message": "The user didn't allow this page."])
            }
        default:
            send(["type": "control_response", "response": ["subtype": "error", "request_id": id ?? "", "error": "not supported"]])
        }
    }

    /// One at a time and in order: two hands on the same Mac would get in each other's way.
    private func inTurn(_ body: @escaping @MainActor () async -> Void) {
        let before = tools
        tools = Task { await before?.value; await body() }
    }
}
