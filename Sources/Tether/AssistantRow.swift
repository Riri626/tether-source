import SwiftUI

/// Connecting your Claude account: what it's for, what it sends, and where things stand.
struct AssistantRow: View {
    @ObservedObject var assistant: Assistant
    let control: ControlEngine
    @Environment(\.sky) private var sky

    private let small = Font.system(size: 13)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Answers and longer jobs").font(.system(size: 14, weight: .medium))
                Spacer()
                if case .ready = assistant.state { Label("On", systemImage: "checkmark.circle.fill").font(small).foregroundStyle(sky.accent) }
            }
            Text(words).font(small).foregroundStyle(sky.soft).fixedSize(horizontal: false, vertical: true)
            HStack { buttons }.buttonStyle(PillButton(small: true)).menuStyle(.button)
            if assistant.isOn {
                Text("What you ask, and the windows, files, reminders, map notes and command results it needs for that, go to Anthropic. Password boxes and password apps never do.")
                    .font(small).foregroundStyle(sky.soft).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var words: String {
        switch assistant.state {
        case .off: "Connect your Claude account to ask Tether anything, look things up on the web and hand over longer jobs. This runs Claude Code, made by Anthropic, on your Mac, and needs a paid Claude plan or a Console account. What you ask goes to Anthropic. Tether isn't made or endorsed by Anthropic."
        case .checking: "Looking for Claude Code…"
        case .missing: "This needs Claude Code, Anthropic's own program, which isn't on this Mac yet. Tether can type Anthropic's install command in Terminal for you, and shows it to you first."
        case .old: "Your Claude Code is too old for this. Update it, then check again."
        case .signedOut: "Sign in with your own account on Anthropic's page. Tether never sees your password."
        case .signingIn: "Finish signing in in your browser, then come back here."
        case .ready(let plan): "Press \(HotKey.words) and ask anything. Uses your own account: \(plan)."
        case .problem(let p): p
        }
    }

    @ViewBuilder var buttons: some View {
        switch assistant.state {
        case .off: Button("Connect Claude…") { assistant.connect() }
        case .checking: ProgressView().controlSize(.small)
        case .missing:
            Button("Install it") { terminal(Assistant.installCommand) }
            Button("Anthropic's instructions") { NSWorkspace.shared.open(Assistant.installPage) }
            again
        case .old:
            Button("Update it") { terminal("claude update") }
            again
        case .signedOut:
            Menu("Sign in") {
                Button("With my Claude account") { assistant.signIn(.account) }
                Button("With Anthropic Console") { assistant.signIn(.console) }
                Button("Another way, in Terminal") { if let p = assistant.path { terminal(Shell.word(p)) } }
            }
            .fixedSize()
            again
            off
        case .signingIn: Button("Cancel") { assistant.cancelSignIn() }
        case .ready: off
        case .problem: again; off
        }
    }

    private var again: some View { Button("Check again") { assistant.check() } }
    private var off: some View { Button("Turn off") { assistant.disconnect() } }

    private func terminal(_ command: String) {
        control.run([.terminal(command)], why: "setting up Claude Code")
        // It may take a minute; look again now and then until it's there.
        Task {
            for _ in 0..<40 {
                try? await Task.sleep(for: .seconds(5))
                if assistant.isReady || !assistant.isOn { return }
                assistant.check()
            }
        }
    }
}
