import AVFoundation
import Speech
import SwiftUI

/// Listens while you talk to Tether. Speech is turned into words on this Mac by Apple's own recognizer; no sound
/// is saved or sent anywhere. The microphone is on only between ⌃⌥T and the end of the conversation.
@MainActor
final class VoiceSession: ObservableObject {
    enum State: Equatable { case off, starting, listening, problem(String) }

    @Published private(set) var state = State.off
    /// What you're saying, as you say it.
    @Published private(set) var words = ""

    /// `more`: another part of a sentence that already started, so it's queued and never taken as an answer.
    var onCommand: ((_ text: String, _ more: Bool) -> Void)?
    /// The part of an unfinished sentence that can start already.
    var ready: ((String) -> (command: String, words: Int)?)?
    var onEnd: (() -> Void)?
    /// Whether what you've said so far is a whole request, so Tether can start without waiting for more.
    var isWhole: ((String) -> Bool)?
    /// Things you may be naming, so "Notes" isn't heard as "notes" and app names come out right.
    var vocabulary: [String] = []

    /// This long without a word ends the conversation.
    nonisolated static let silence: TimeInterval = 30

    private var engine: AVAudioEngine?
    private var ears: Ears?
    private var work: Task<Void, Never>?
    private var lastWord = Date()

    /// For drawing the pill without a microphone (--viewshot).
    func pretend(_ state: State, _ words: String = "") { self.state = state; self.words = words }

    func start() {
        guard state == .off || isProblem else { return }
        state = .starting
        words = ""
        work = Task { [weak self] in
            do { try await self?.listen() } catch is CancellationError {} catch let p as Problem { self?.fail(p.words) } catch {
                Log.error("[voice] \(error)")
                self?.fail("I couldn't start listening. Try again.")
            }
        }
    }

    func end() {
        guard state != .off else { return }
        work?.cancel(); work = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop(); engine = nil
        if let ears { Task { await ears.finish() } }
        ears = nil
        state = .off
        words = ""
        onEnd?()
    }

    /// Stops the microphone but leaves the bar open for typing.
    var isOn: Bool { state == .starting || state == .listening }

    /// Something is happening, so don't count this as silence.
    func keepAlive() { lastWord = Date() }

    private struct Problem: Error { let words: String }
    private var isProblem: Bool { if case .problem = state { true } else { false } }

    private func fail(_ text: String) {
        end()
        state = .problem(text)
        Log.error("[voice] \(text)")
    }

    private func listen() async throws {
        let allowed = await AVCaptureDevice.requestAccess(for: .audio)
        try Task.checkCancellation()   // the bar was closed while macOS asked
        guard allowed else {
            throw Problem(words: "Turn on Microphone for Tether in System Settings › Privacy & Security.")
        }
        let ears = try await Ears.make(vocabulary: vocabulary)
        try Task.checkCancellation()
        self.ears = ears
        guard var engine = try Self.microphone(into: ears) else { throw Problem(words: "I can't find a microphone.") }
        self.engine = engine
        var lost: Date?
        state = .listening
        lastWord = Date()
        Log.info("[voice] listening")

        var checked = "", whole = false, unfinished = false
        var started = 0, candidate = "", since = Date()   // words already acted on, and the part waiting to be sure
        while !Task.isCancelled {
            try await Task.sleep(for: .milliseconds(50))
            if let problem = await ears.problem { throw Problem(words: problem) }
            // Headphones connecting, or a video starting to play in them, stops the microphone. Pick it up again and go on.
            if !engine.isRunning {
                let since = lost ?? Date()
                lost = since
                guard Date().timeIntervalSince(since) < 6 else { throw Problem(words: "I lost the microphone. Press \(HotKey.words) to go on.") }
                engine.inputNode.removeTap(onBus: 0)
                engine.stop()
                try await Task.sleep(for: .milliseconds(200))
                if let again = try? Self.microphone(into: ears) {
                    engine = again; self.engine = again
                    lastWord = Date()
                    Log.info("[voice] the microphone switched, still listening")
                }
                continue
            }
            if let l = lost, Date().timeIntervalSince(l) > 6 { lost = nil }
            let (now, ended) = await ears.listen(whole: !checked.isEmpty && whole, unfinished: unfinished)
            let rest = Self.dropping(started, from: now)
            if now != checked { checked = now; unfinished = ControlPlanner.isUnfinished(rest); whole = !rest.isEmpty && isWhole?(rest) ?? false; if whole { continue } }
            // Starts on the first part while you're still saying the rest, once it has stopped changing.
            if !ended, let part = ready?(rest) {
                if part.command != candidate { candidate = part.command; since = Date() }
                else if Date().timeIntervalSince(since) >= 0.15 {
                    onCommand?(part.command, started > 0)
                    started += part.words; candidate = ""; checked = ""
                }
            } else { candidate = "" }
            if !now.isEmpty, now != words { words = now }
            if !now.isEmpty { lastWord = Date() }
            if ended {
                let said = try await ears.takeSentence(whole: whole)
                let more = started > 0, left = Self.dropping(started, from: said)
                checked = ""; whole = false; unfinished = false; started = 0; candidate = ""
                try Task.checkCancellation()
                guard !said.isEmpty else { continue }
                words = said
                if !left.isEmpty { onCommand?(left, more) }
            } else if now.isEmpty, Date().timeIntervalSince(lastWord) >= Self.silence {
                Log.info("[voice] quiet for \(Int(Self.silence)) s, stopped listening")
                return end()
            }
        }
    }

    nonisolated static func dropping(_ n: Int, from s: String) -> String { n == 0 ? s : s.split(separator: " ").dropFirst(n).joined(separator: " ") }

    /// Outside the main actor: the sound arrives on its own thread.
    nonisolated private static func feed(_ engine: AVAudioEngine, into ears: Ears) {
        let hear = ears.hear
        engine.inputNode.installTap(onBus: 0, bufferSize: 2048, format: nil) { buffer, _ in hear(buffer) }
    }

    /// The microphone in use right now, running. Nil if there isn't one.
    private static func microphone(into ears: Ears) throws -> AVAudioEngine? {
        let engine = AVAudioEngine()
        guard engine.inputNode.outputFormat(forBus: 0).sampleRate > 0 else { return nil }
        feed(engine, into: ears)
        engine.prepare()
        do { try engine.start() } catch { engine.inputNode.removeTap(onBus: 0); throw error }
        return engine
    }
}

/// Turns a stream of sound into sentences. Every sentence gets its own recognizer, and the next one is always
/// ready, so nothing you say is lost in between or mixed into the sentence before.
actor Ears {
    private final class Current: @unchecked Sendable {
        private let lock = NSLock()
        private var one: SpeechText
        init(_ one: SpeechText) { self.one = one }
        var now: SpeechText { lock.withLock { one } }
        func swap(_ new: SpeechText) { lock.withLock { one = new } }
    }

    /// Knows when you last made a sound. The room's own noise is learned as it goes.
    final class Loudness: @unchecked Sendable {
        private let lock = NSLock()
        private var room: Float = -50, lastLoud = Date()

        func hear(_ b: AVAudioPCMBuffer) {
            guard let d = b.floatChannelData?[0], b.frameLength > 0 else { return }
            var sum: Float = 0
            for i in 0..<Int(b.frameLength) { sum += d[i] * d[i] }
            let level = max(10 * log10(sum / Float(b.frameLength) + 1e-12), -90)
            lock.withLock {
                // Falls quickly to the quietest moments, rises slowly, so talking doesn't count as the room.
                room += (level - room) * (level < room ? 0.3 : 0.005)
                if level > max(room + 9, -55) { lastLoud = Date() }
            }
        }

        var quietFor: TimeInterval { lock.withLock { Date().timeIntervalSince(lastLoud) } }
    }

    /// You've finished a sentence after this much quiet. In a room that's never quiet, no new words for a while also counts.
    /// "Open Notes" needs no more words, so a short pause is enough. "Search for the…" may go on.
    /// "Search YouTube for" can't be the end, so there's time to think of the rest.
    static let pause: TimeInterval = 0.7, shortPause: TimeInterval = 0.35, longPause: TimeInterval = 2.5, noNewWords: TimeInterval = 2

    private var shown = "", changed = Date()
    private let loudness = Loudness()
    private let current: Current
    private let vocabulary: [String]
    private var next: Task<SpeechText, Error>
    nonisolated let hear: @Sendable (AVAudioPCMBuffer) -> Void

    static func make(vocabulary: [String]) async throws -> Ears { Ears(try await SpeechText.make(vocabulary: vocabulary), vocabulary) }

    private init(_ first: SpeechText, _ vocabulary: [String]) {
        let current = Current(first)
        self.current = current
        self.vocabulary = vocabulary
        next = Task { try await SpeechText.make(vocabulary: vocabulary) }
        let loudness = loudness
        hear = { loudness.hear($0); current.now.hear($0) }
    }

    /// What's been said so far, and whether that was the end of the sentence.
    func listen(whole: Bool = false, unfinished: Bool = false) async -> (text: String, ended: Bool) {
        let now = await current.now.text
        if now != shown { shown = now; changed = Date() }
        guard !now.isEmpty else { return (now, false) }
        let same = Date().timeIntervalSince(changed)
        if unfinished { return (now, loudness.quietFor >= Self.longPause && same >= Self.longPause || same >= Self.longPause * 2) }
        return (now, loudness.quietFor >= (whole ? Self.shortPause : Self.pause) && same >= 0.2 || same >= (whole ? 0.9 : Self.noNewWords))
    }

    var problem: String? { get async { await current.now.problem } }

    /// Settles what was said and starts on the next sentence.
    func takeSentence(whole: Bool = false) async throws -> String {
        let old = current.now
        current.swap(try await next.value)
        shown = ""; changed = Date()
        let words = vocabulary
        next = Task { try await SpeechText.make(vocabulary: words) }
        return await old.finish(within: whole ? 0.25 : 1.5)
    }

    func finish() async {
        await current.now.cancel()
        if let spare = try? await next.value { await spare.cancel() }
    }
}

/// One sentence: sound in, words out.
actor SpeechText {
    private let analyzer: SpeechAnalyzer
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private var final = "", guess = ""
    private(set) var problem: String?
    private var isDone = false
    private var results: Task<Void, Never>?
    nonisolated let hear: @Sendable (AVAudioPCMBuffer) -> Void

    struct Unavailable: Error, CustomStringConvertible { let description: String }

    static func make(vocabulary: [String]) async throws -> SpeechText {
        guard SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else {
            throw Unavailable(description: "speech recognition isn't available for \(Locale.current.identifier)")
        }
        let module = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            Log.info("[voice] getting Apple's speech model for \(locale.identifier)")
            try await request.downloadAndInstall()
        }
        let converter = try await AnalyzerInputConverter.converter(compatibleWith: [module])
        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
        let analyzer = SpeechAnalyzer(modules: [module])
        let context = AnalysisContext()
        context.contextualStrings = [.general: Array(vocabulary.prefix(100))]
        try await analyzer.setContext(context)
        try await analyzer.start(inputSequence: stream)
        nonisolated(unsafe) let convert = converter
        let me = SpeechText(analyzer: analyzer, input: input) { buffer in
            for piece in (try? convert.convert(buffer, at: nil)) ?? [] { input.yield(piece) }
        }
        await me.follow(module)
        return me
    }

    private init(analyzer: SpeechAnalyzer, input: AsyncStream<AnalyzerInput>.Continuation, hear: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        self.analyzer = analyzer; self.input = input; self.hear = hear
    }

    private func follow(_ module: SpeechTranscriber) {
        results = Task {
            do {
                for try await r in module.results { add(String(r.text.characters), sure: r.isFinal) }
            } catch is CancellationError {} catch {
                Log.error("[voice] recognizer stopped: \(error)")
                problem = "I stopped being able to hear you. Try again."
            }
            isDone = true
        }
    }

    private func add(_ text: String, sure: Bool) {
        if sure { final += text; guess = "" } else { guess = text }
    }

    var text: String { (final + guess).trimmingCharacters(in: .whitespacesAndNewlines) }

    /// No more sound: waits a moment for the last words to settle and returns them all.
    func finish(within limit: TimeInterval) async -> String {
        let start = Date()
        input.finish()
        let analyzer = analyzer
        Task { try? await analyzer.finalizeAndFinishThroughEndOfInput() }
        while !isDone, Date().timeIntervalSince(start) < limit { try? await Task.sleep(for: .milliseconds(15)) }
        let said = text
        if !isDone { cancel() }
        return said
    }

    func cancel() {
        input.finish()
        results?.cancel()
        let analyzer = analyzer
        Task { await analyzer.cancelAndFinishNow() }
    }
}

/// What a sentence means while Tether is talking with you.
enum Spoken: Equatable {
    case stop, goodbye, yes, no
    case instead(String)
    case command(String)

    static func meaning(of raw: String, busy: Bool, asking: Bool) -> Spoken? {
        let edges = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let said = raw.trimmingCharacters(in: edges)
        let t = ReminderEngine.plain(said).replacingOccurrences(of: #"[^\w' ]"#, with: "", options: .regularExpression)
        guard !t.isEmpty else { return nil }
        func whole(_ p: String) -> Bool { t.range(of: "^(\(p))$", options: .regularExpression) != nil }
        if whole("(ok(ay)? |alright )?(that's all|that's it|i'm done|we're done|stop listening|goodbye|bye|thanks|thank you)( tether| for now| thanks| thank you)?") { return .goodbye }
        if whole("(tether |please )?(stop|cancel|never ?mind|forget it|hold on|wait|quit it|stop (it|that|now|everything))( please)?") { return .stop }
        if asking {
            // Only a clear yes counts; anything else leaves the question open.
            if whole("(yes|yeah|yep|yup|sure|ok|okay)( please| do it| go ahead| that's (fine|okay|right))?|(yes )?(do it|go ahead|run it)") { return .yes }
            if whole("(no|nope|nah|don't|no don't|no thanks|don't do (it|that))") { return .no }
        }
        // "No, open Safari instead", "actually, scroll up". "No, close Notes" is often heard as "not close Notes".
        if let r = t.range(of: #"^((no|nope|nah|not|actually|wait|sorry|i mean|i meant|i said|oh)\b[ ,]*)+"#, options: .regularExpression) {
            let lead = t[r].trimmingCharacters(in: .whitespaces)
            let count = t[r.upperBound...].split(separator: " ").count
            let rest = said.split(separator: " ").suffix(count).joined(separator: " ").replacingOccurrences(of: #",? instead$"#, with: "", options: .regularExpression)
            if rest.isEmpty { return busy || asking ? .stop : nil }
            if ControlPlanner.startsLikeCommand(rest) || (busy || asking) && !lead.hasPrefix("not") { return busy || asking ? .instead(rest) : .command(rest) }
        }
        // "Don't close that" is never a request to close it.
        if t.range(of: #"^(please )?(don't|dont|do not|never) "#, options: .regularExpression) != nil, t.range(of: "^(please )?(don't|dont|do not) (forget|let me forget)", options: .regularExpression) == nil {
            return asking ? .no : busy ? .stop : nil
        }
        // Small talk with yourself isn't a request.
        if !asking, whole("(yes|yeah|yep|yup|ok|okay|sure|right|cool|nice|great|perfect|hmm+|um+|uh+|oh)( (yes|yeah|okay|ok|cool|nice|great|perfect))?") { return nil }
        return asking ? nil : .command(said.replacingOccurrences(of: #"^(hey |ok |okay )?tether,? "#, with: "", options: [.regularExpression, .caseInsensitive]))
    }
}
