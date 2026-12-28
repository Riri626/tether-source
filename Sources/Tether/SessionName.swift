import Foundation

/// Names work in an AI app from its session: "Tether", then "Tether - Marketing" once it's clear which side of it
/// you're on. The project comes from the session's title and the side from a fixed list, never from loose words on
/// the screen: menus, arrows and cut-off words once became "Garden Sessions v Plann".
enum SessionName {
    static func isSession(_ snap: ActivitySnapshot) -> Bool { FocusEngine.aiChatTopic(snap) != nil }

    /// What the session is about, and whether that's a whole project, so the side of it is worth finding.
    struct Subject: Equatable { let name: String, isProject: Bool }

    static func subject(_ title: String, projects: [String]) -> Subject {
        let words = title.split(separator: " ")
        // One or two words name a project. More usually say what you're doing already.
        if words.count <= 2 { return Subject(name: title, isProject: true) }
        let found = projects.filter { mentions($0, in: title) }.max { $0.count < $1.count }
        return found.map { Subject(name: $0, isProject: true) } ?? Subject(name: title, isProject: false)
    }

    /// It opens the title ("Tether site") or is what the work is for ("Fix the bar in Tether"). Anywhere else it may be any word.
    static func mentions(_ project: String, in title: String) -> Bool {
        let p = project.trimmingCharacters(in: .whitespaces), words = p.lowercased().split(separator: " ").map(String.init)
        guard p.count >= 3, (1...3).contains(words.count), !Set(words).isSubset(of: FocusEngine.genericWords.union(["app", "website", "site", "claude", "chatgpt"])) else { return false }
        let e = NSRegularExpression.escapedPattern(for: p)
        return title.range(of: #"(^|\b(in|for|of|on|to|from) (the |my )?)"# + e + #"(?![\p{L}\p{N}])"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func joined(_ project: String, _ area: WorkArea?) -> String { area?.label.map { "\(project) - \($0)" } ?? project }

    /// "Tether - Marketing" → "Tether" and "Marketing". Only for sides Tether itself adds.
    static func split(_ name: String) -> (project: String, area: String?) {
        guard let r = name.range(of: " - ", options: .backwards) else { return (name, nil) }
        let end = String(name[r.upperBound...])
        return WorkArea.allCases.contains { $0.label == end } ? (String(name[..<r.lowerBound]), end) : (name, nil)
    }

    /// One look can be wrong and work wanders, so a side changes only when two looks in a row agree.
    struct Side {
        private(set) var area: WorkArea?
        private var maybe: WorkArea?
        mutating func saw(_ a: WorkArea) {
            guard a.label != nil, a != area else { maybe = nil; return }
            if area == nil || maybe == a { area = a; maybe = nil } else { maybe = a }
        }
    }
}

extension WorkArea {
    /// Nil for things that aren't a side of a project.
    var label: String? {
        switch self {
        case .development: "Development"
        case .design: "Design"
        case .marketing: "Marketing"
        case .writing: "Writing"
        case .research: "Research"
        case .planning: "Planning"
        case .other: nil
        }
    }
}
