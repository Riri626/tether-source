import SwiftUI

/// Small hints the first time something happens, at most one a day, each only once. They start when the tutorial ends.
@MainActor
final class Tips: ObservableObject {
    enum Tip: String, CaseIterable {
        case firstNudge, firstPromise, followUp, map, connect
        var words: String {
            switch self {
            case .firstNudge: "Really for this? Say so and I'll remember. Only if it's true."
            case .firstPromise: "I added this because you said you'd do it."
            case .followUp: "You can keep going: now search for the unit circle."
            case .map: "You've worked on this on two days, so I put it on your map."
            case .connect: "For longer jobs you can connect Claude."
            }
        }
    }

    /// A quiet line on your first few nudges, not a tip for the day.
    static let nudges = 3

    weak var model: AppModel?
    @Published var isOn: Bool { didSet { store?.set(isOn, forKey: "tipsOn") } }
    /// After the tutorial. If you turned them off before, they stay off.
    func start() { if store?.object(forKey: "tipsOn") == nil { isOn = true } }
    private var shown: [String]
    private var last: Date?
    private let store: UserDefaults?

    init(store: UserDefaults?) {
        self.store = store
        isOn = store?.bool(forKey: "tipsOn") ?? false
        shown = store?.stringArray(forKey: "tipsShown") ?? []
        last = store?.object(forKey: "tipsLast") as? Date
    }

    /// The words, if this is the moment for them; then they count as shown.
    func take(_ t: Tip, now: Date = Date()) -> String? {
        guard isOn, !shown.contains(t.rawValue), last.map({ AppModel.dayKey($0) != AppModel.dayKey(now) }) ?? true else { return nil }
        shown.append(t.rawValue); last = now
        store?.set(shown, forKey: "tipsShown"); store?.set(now, forKey: "tipsLast")
        return t.words
    }

    /// The quiet line on a nudge. Also for people who never did the tutorial, unless they turned tips off.
    func nudgeLine() -> String? {
        let t = Tip.firstNudge
        guard isOn || store?.object(forKey: "tipsOn") == nil, shown.filter({ $0 == t.rawValue }).count < Self.nudges else { return nil }
        shown.append(t.rawValue); store?.set(shown, forKey: "tipsShown")
        return t.words
    }

    var off: BubbleAction { BubbleAction(label: "No more tips") { [weak self] in self?.isOn = false } }

    /// A tip in a bar of its own.
    func show(_ t: Tip, action: BubbleAction? = nil) {
        guard model?.quiet != true, let words = take(t) else { return }
        BubbleController.shared.show(Bubble(kind: .advice, title: "Tip", message: words, actions: [action, off].compactMap { $0 }, seconds: 12))
    }
}
