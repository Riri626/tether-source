import SwiftUI

/// Where answers appear: a card just below the bar, so you can read, copy and ask on.
@MainActor
final class AnswerCard: ObservableObject {
    static let shared = AnswerCard()

    @Published private(set) var asked = ""
    @Published private(set) var text = ""
    @Published private(set) var step: String?
    @Published private(set) var problem = false
    private(set) var panel: NSPanel?
    private var leave: Task<Void, Never>?

    var isShown: Bool { panel != nil }
    static let width: CGFloat = 600, tallest: CGFloat = 380

    func begin(_ question: String) {
        leave?.cancel()
        asked = question; text = ""; step = "Thinking"; problem = false
        if panel == nil { show() }
    }

    func write(_ t: String) { text = t; if !t.isEmpty { step = nil } }
    func doing(_ s: String) { step = s }

    /// `brief`: only says a job is done, so it needn't stay.
    func finish(_ answer: String, brief: Bool) {
        text = answer; step = nil
        if brief { leaveSoon(6) }
    }

    func fail(_ words: String) { text = words; step = nil; problem = true }

    func stopped() {
        step = nil
        if text.isEmpty { hide() }
    }

    func leaveSoon(_ seconds: Double) {
        leave?.cancel()
        leave = Task { try? await Task.sleep(for: .seconds(seconds)); if !Task.isCancelled { hide() } }
    }
    func stay() { leave?.cancel() }

    var onHide: (() -> Void)?

    func hide() {
        leave?.cancel()
        guard let p = panel else { return }
        panel = nil
        p.close()
        onHide?()
    }

    /// For drawing it without a panel (--viewshot).
    func pretend(_ q: String, _ t: String, step s: String? = nil) { asked = q; text = t; step = s }

    private func show() {
        let size = NSSize(width: Self.width + BubbleController.margin * 2, height: 120)
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        TopStack.dress(p)
        // Grows down as the answer comes in.
        let host = NSHostingView(rootView: AnswerView(card: self).fixedSize().onGeometryChange(for: CGSize.self, of: \.size) { [weak self] s in
            guard let p = self?.panel, s.height > 10 else { return }
            p.setContentSize(s); TopStack.arrange()
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top))
        host.sizingOptions = []
        p.contentView = host
        panel = p
        TopStack.arrange()
        p.orderFrontRegardless()
    }
}

struct AnswerView: View {
    @ObservedObject var card: AnswerCard
    @State private var height: CGFloat = 0
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(card.asked).font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.7)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
                if !card.text.isEmpty, card.step == nil, !card.problem {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(card.text, forType: .string)
                        copied = true
                        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                    } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc").frame(width: 22, height: 18).contentShape(Rectangle()) }
                        .help("Copy").accessibilityLabel(copied ? "Copied" : "Copy the answer")
                }
                Button { card.hide() } label: { Image(systemName: "xmark").frame(width: 22, height: 18).contentShape(Rectangle()) }
                    .help("Close").accessibilityLabel("Close the answer")
            }
            .buttonStyle(.plain).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(0.8))
            if !card.text.isEmpty {
                ScrollView {
                    AnswerText(text: card.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self, of: \.size.height) { height = $0 }
                }
                .frame(height: min(max(height, 18), AnswerCard.tallest - 90))
                .scrollBounceBehavior(.basedOnSize)
            }
            if let s = card.step {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(.white)
                    Text(s + "…").font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.85)).lineLimit(1).truncationMode(.middle)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 15)
        .frame(width: AnswerCard.width, alignment: .leading)
        .background(Color(red: 0.05, green: 0.08, blue: 0.16).opacity(0.72), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(BubbleController.margin)
        .onHover { if $0 { card.stay() } }
        .environment(\.controlActiveState, .key)
        .environment(\.colorScheme, .dark)
        .environment(\.openURL, OpenURLAction { u in ["http", "https"].contains(u.scheme ?? "") ? .systemAction : .discarded })
    }
}

/// Light Markdown: paragraphs, lists, code and bold.
struct AnswerText: View {
    let text: String

    enum Block: Equatable { case words(String), item(mark: String, String, depth: Int), title(String), code(String) }

    static func blocks(_ s: String) -> [Block] {
        var out: [Block] = [], code: [String]?, open: [String] = []
        func flush() { if !open.isEmpty { out.append(.words(open.joined(separator: "\n"))); open = [] } }
        for raw in s.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if let c = code { out.append(.code(c.joined(separator: "\n"))); code = nil } else { flush(); code = [] }
                continue
            }
            if code != nil { code!.append(raw); continue }
            if line.isEmpty { flush(); continue }
            let depth = min(raw.prefix { $0 == " " }.count / 2, 3)
            if let r = line.range(of: #"^#{1,6} +"#, options: .regularExpression) { flush(); out.append(.title(String(line[r.upperBound...]))) }
            else if let r = line.range(of: #"^[-*•] +"#, options: .regularExpression) { flush(); out.append(.item(mark: "•", String(line[r.upperBound...]), depth: depth)) }
            else if let r = line.range(of: #"^\d{1,3}[.)] +"#, options: .regularExpression) { flush(); out.append(.item(mark: line[r].trimmingCharacters(in: .whitespaces), String(line[r.upperBound...]), depth: depth)) }
            else { open.append(line) }
        }
        // Still being written.
        if let c = code { out.append(.code(c.joined(separator: "\n"))) }
        flush()
        return out
    }

    private func inline(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(Self.blocks(text).enumerated()), id: \.offset) { _, b in
                switch b {
                case .words(let s): Text(inline(s))
                case .title(let s): Text(inline(s)).fontWeight(.semibold)
                case .item(let mark, let s, let depth):
                    HStack(alignment: .firstTextBaseline, spacing: 7) { Text(mark).monospacedDigit().foregroundStyle(.white.opacity(0.65)); Text(inline(s)) }
                        .padding(.leading, CGFloat(depth) * 16)
                case .code(let s):
                    Text(s).font(.system(size: 12.5, design: .monospaced)).padding(.horizontal, 12).padding(.vertical, 9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
        .font(.system(size: 14.5)).lineSpacing(3)
        .foregroundStyle(.white)
        .tint(Color(red: 0.6, green: 0.82, blue: 1))
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
}
