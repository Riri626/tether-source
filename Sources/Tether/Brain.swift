import Foundation
import FoundationModels

// MARK: - Structured outputs (guided generation on Apple's on-device model)

@Generable
enum FocusCall: String {
    case onTask
    case offTask
    case neutral
}

/// A strict look at one message Me sent that sounds like a promise.
@Generable
struct ReminderCheck {
    @Guide(description: "What Me has to do later because of the marked message, in one short sentence. Say 'nothing' if there is nothing.")
    var job: String

    @Guide(description: "Who has to do it: me, someoneElse, or nobody.")
    var who: Doer

    @Guide(description: "True if it is a real errand, delivery, call, appointment or piece of work worth writing on a to-do list. False for chatting, replying, coming online, eating, sleeping, showering, jokes, or something being done right now.")
    var worthReminder: Bool

    @Guide(description: "True if the conversation shows it was already done, cancelled or turned down.")
    var alreadyHandled: Bool

    @Guide(description: "The to-do as a short instruction using the words of the conversation: starts with a verb, at most 8 words, says what the thing is and who it is for.")
    var title: String
}

@Generable
enum Doer: String { case me, someoneElse, nobody }

/// A look at one message someone sent Me that sounds like it asks for work.
@Generable
struct RequestCheck {
    @Guide(description: "What the marked message wants, in under 12 words.")
    var wants: String

    @Guide(description: "Who the message wants to do it. me: the reader, also when no name is given, and for feedback or ideas for something Me is making, even if another person does a first step. sender: the writer will do it themselves. otherPerson: a person named or described in it. nobody: there is nothing to do.")
    var who: AskedOf

    @Guide(description: "errand: getting, bringing, sending or arranging something for someone. work: making, changing, fixing or finishing something for school, a job, a club or a project, also feedback on it. inTheChat: a question or help that is answered right there in the messages. game: a move or choice in a game or sport. food: eating, drinking or getting food. talk: joking, teasing, opinions, advice about life, or asking to hang out, call or come online.")
    var kind: PromiseKind

    @Guide(description: "True if the messages after it show it was already done, cancelled or turned down.")
    var alreadyHandled: Bool

    @Guide(description: "The to-do as a short instruction using the words of the marked message: starts with a verb, 3 to 10 words, says what the thing is.")
    var title: String
}

@Generable
enum AskedOf: String { case me, sender, otherPerson, nobody }

/// The second look at a promise without a time: those are mostly talk.
@Generable
struct PromiseCheck {
    @Guide(description: "What the marked message is about, in under 10 words.")
    var about: String

    @Guide(description: "errand: getting, bringing, sending or arranging something for someone. work: making, fixing or finishing something for school, a job, a club or a project. inTheChat: help or an answer given right there in the messages. game: a move or choice in a game or sport. food: eating, drinking or getting food for oneself. talk: joking, teasing, boasting, feelings or plans to relax.")
    var kind: PromiseKind
}

@Generable
enum PromiseKind: String { case errand, work, inTheChat, game, food, talk }

/// Which side of a project the user is on, from the newest part of an AI session.
@Generable
struct AreaCheck {
    @Guide(description: "What the user and the assistant are doing right now, in under 12 words.")
    var doing: String

    @Guide(description: "development: code, bugs, tests, builds, releases, servers or hardware. design: how something looks, layouts, colors, icons or pictures. marketing: getting people to know, download or buy it: launches, posts on social sites and forums, ads, videos, emails or outreach. writing: an essay, article or document that is not there to get people to use the project. research: finding facts or comparing options. planning: deciding what to do, lists of features or schedules. other: anything else, homework, or not clear.")
    var area: WorkArea
}

@Generable
enum WorkArea: String, CaseIterable { case development, design, marketing, writing, research, planning, other }

/// What is on one screen. The description comes first, so the call is based on it and not on a guess.
@Generable
struct ScreenVerdict {
    @Guide(description: "What the user is doing, in under 12 words, using only what the screen text shows.")
    var activity: String

    @Guide(description: "onTask for any work or study, offTask for entertainment, social media, casual chatting, shopping or games, neutral for utilities, empty pages or when you can't tell.")
    var call: FocusCall

    @Guide(description: "If onTask: the subject of the work in 2 to 5 words copied from the screen. Not the app or site name. Otherwise empty.")
    var topic: String
}

/// The last check before a nudge: is this screen really a distraction, or part of what the user is doing?
@Generable
struct NudgeCheck {
    @Guide(description: "True if this screen helps with the user's task or is the same work in another tab or app: an AI assistant or search used for it, a doc, notes, a reference, a dashboard or tool for the project.")
    var partOfTask: Bool

    @Guide(description: "True only for entertainment, social media, games, shopping, or casual chatting with friends that has nothing to do with the task.")
    var distraction: Bool

    @Guide(description: "Why, in under 12 words.")
    var why: String
}

// MARK: - Brain

/// All AI runs here, on Apple's on-device model. Each call gets a fresh session so context never piles up.
enum Brain {
    static var status: String {
        switch SystemLanguageModel.default.availability {
        case .available: return "On-device model ready"
        case .unavailable(.appleIntelligenceNotEnabled): return "Turn on Apple Intelligence in System Settings"
        case .unavailable(.deviceNotEligible): return "This Mac can't run Apple Intelligence"
        case .unavailable(.modelNotReady): return "On-device model is still downloading"
        case .unavailable(let other): return "Model unavailable: \(other)"
        }
    }

    /// Why there's no model: a switch, a download that finishes by itself, or a Mac that can't.
    enum Missing { case off, downloading, cant }
    static var missing: Missing {
        switch SystemLanguageModel.default.availability {
        case .unavailable(.deviceNotEligible): .cant
        case .unavailable(.modelNotReady): .downloading
        default: .off
        }
    }

    static var isAvailable: Bool { SystemLanguageModel.default.availability == .available }

    // No concrete examples in these prompts: the small on-device model copies them into its answers.
    static let screenInstructions = """
        You describe one screen of a student's Mac. You get the app, the window title, the web address and \
        the text read from the window. Use only that; never guess at anything it doesn't show.
        Homework, studying, reading, writing, coding, research and building something are onTask, whatever \
        the subject. AI assistants, docs, developer tools and dashboards are onTask when the text shows work. \
        Entertainment, social feeds, casual chats, shopping and games are offTask, unless the content itself \
        is study or work material. Settings, email lists, calendars, sign-in pages, empty tabs and error \
        pages are neutral. What a text is about is not what the user is doing: someone writing or reading \
        about a thing is writing or reading, not doing that thing. Judge the main content, not sidebars, menus or lists of other chats.
        """

    static let nudgeCheckInstructions = """
        You double-check a focus app before it interrupts a student. It wants to tell them to get back to \
        their task. Look at what is actually on screen and decide whether that would be wrong.
        People work across many tabs and apps at once: a doc in one tab and ChatGPT helping write it in \
        another, a video tutorial, notes, a dashboard for their project, coding tools. All of that is part \
        of the task. Anything about the same subject counts too: a video that teaches the subject of the task is part of the task. Only entertainment, social media, games, shopping \
        and casual chats with friends that have nothing to do with the task are real distractions. \
        When unsure, it is not a distraction.
        """

    static func checkNudge(_ prompt: String) async throws -> NudgeCheck {
        let session = LanguageModelSession(instructions: nudgeCheckInstructions)
        return try await session.respond(to: prompt, generating: NudgeCheck.self,
                                         options: GenerationOptions(sampling: .greedy)).content
    }

    static func judgeScreen(_ prompt: String) async throws -> ScreenVerdict {
        try await ScreenJudge.shared.judge(prompt)
    }

    static func workArea(session: String, text: String) async throws -> WorkArea {
        let s = LanguageModelSession(instructions: """
            You sort one conversation with an AI assistant by the kind of work it is. You get the name of the project \
            and the text on the screen, newest last. Judge what the user is asking for and what is being done, most of \
            all in the newest lines. The project being an app does not make it development: advertising an app is \
            marketing. The assistant running commands or editing files does not make it development either, if they are \
            for a post, a picture or a document.
            """)
        return try await s.respond(to: "Project: \(session)\nText on the screen:\n\"\"\"\n\(text)\n\"\"\"", generating: AreaCheck.self,
                                   options: GenerationOptions(sampling: .greedy, maximumResponseTokens: 80)).content.area
    }

    static let checkInstructions = """
        You decide whether one text message puts a job on the user's to-do list. The user is "Me". \
        The message to judge is marked with >>>. The other lines are only context.
        A job is Me's only if Me said Me will do it, or Me said yes to doing it. If Me is telling, asking or \
        reminding someone else to do something, it is someoneElse's job. If the other person offered to do \
        it and Me said okay, it is someoneElse's job.
        Be strict: a wrong or pointless reminder is worse than a missed one.
        """

    static func check(conversation: String) async throws -> ReminderCheck {
        let session = LanguageModelSession(instructions: checkInstructions)
        return try await session.respond(to: conversation, generating: ReminderCheck.self,
                                         options: GenerationOptions(sampling: .greedy)).content
    }

    static func checkRequest(conversation: String) async throws -> RequestCheck {
        let session = LanguageModelSession(instructions: """
            You sort one text message that someone sent to the user, "Me". It is marked with >>>. The other lines are \
            only context; the ones after it show what happened next. Decide whether it gives Me a piece of work to do \
            later: a task, an errand, or a change wanted in something Me is making. A message about what the sender \
            does, or meant for another person, is not for Me.
            """)
        return try await session.respond(to: conversation, generating: RequestCheck.self,
                                         options: GenerationOptions(sampling: .greedy, maximumResponseTokens: 160)).content
    }

    static func checkPromise(conversation: String) async throws -> PromiseCheck {
        let session = LanguageModelSession(instructions: """
            You sort one text message, marked with >>>, by what kind of thing the user, "Me", says they will do. \
            The other lines are only context; the ones after it show what happened next.
            """)
        return try await session.respond(to: conversation, generating: PromiseCheck.self,
                                         options: GenerationOptions(sampling: .greedy)).content
    }

    static var nowLine: String {
        let f = DateFormatter()
        f.dateFormat = "EEEE, MMMM d yyyy, h:mm a"
        return "Now: \(f.string(from: Date()))"
    }
}

/// Keeps one prewarmed session ready, so the instructions are already processed when you switch windows.
actor ScreenJudge {
    static let shared = ScreenJudge()
    private var warm: LanguageModelSession?

    func prewarm() {
        guard Brain.isAvailable, warm == nil else { return }
        let s = LanguageModelSession(instructions: Brain.screenInstructions)
        s.prewarm()
        warm = s
    }

    func judge(_ prompt: String) async throws -> ScreenVerdict {
        let session = warm ?? LanguageModelSession(instructions: Brain.screenInstructions)
        warm = nil
        defer { prewarm() }
        return try await session.respond(to: prompt, generating: ScreenVerdict.self,
                                         options: GenerationOptions(sampling: .greedy, maximumResponseTokens: 120)).content
    }
}
