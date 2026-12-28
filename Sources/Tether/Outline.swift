import AppKit
import ApplicationServices

/// What's in a window, as numbered lines, read the way a screen reader does. Only made when an answer or a job needs
/// it; password boxes are never read and password apps are left alone (see AssistantTools).
enum Outline {
    struct Item: @unchecked Sendable { let element: AXUIElement; let role: String; let label: String }

    struct Page: @unchecked Sendable {
        var title = ""
        var lines: [String] = []
        var items: [Int: Item] = [:]
        var letters = 0
        var loading = false

        /// Long windows come in parts.
        func part(_ n: Int, size: Int) -> (text: String, parts: Int) {
            var parts: [String] = [""]
            for l in lines {
                if parts[parts.count - 1].count + l.count > size, !parts[parts.count - 1].isEmpty { parts.append("") }
                parts[parts.count - 1] += l + "\n"
            }
            return (parts.indices.contains(n - 1) ? parts[n - 1] : "", parts.count)
        }
    }

    private static let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                                kAXPlaceholderValueAttribute, kAXHelpAttribute, kAXEnabledAttribute, kAXSelectedAttribute, kAXChildrenAttribute, "AXLoaded"]

    /// Several facts about one part in one question: a page has thousands of parts, and each question takes time.
    private struct Part {
        var role = "", subrole = "", title = "", about = "", value = "", placeholder = "", help = ""
        var enabled = true, selected = false, loaded: Bool?, kids: [AXUIElement] = []

        init(_ e: AXUIElement) {
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(e, names as CFArray, AXCopyMultipleAttributeOptions(), &raw) == .success, let v = raw as? [AnyObject], v.count == names.count else { return }
            func text(_ i: Int) -> String { ((v[i] as? String) ?? (v[i] as? NSAttributedString)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            role = text(0); subrole = text(1); title = text(2); about = text(3)
            value = text(4); placeholder = text(5); help = text(6)
            if value.isEmpty, let n = v[4] as? NSNumber { value = n.stringValue }
            enabled = (v[7] as? NSNumber)?.boolValue ?? true
            selected = (v[8] as? NSNumber)?.boolValue ?? false
            kids = v[9] as? [AXUIElement] ?? []
            loaded = (v[10] as? NSNumber)?.boolValue
        }
    }

    static let fields: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]

    private static func kind(_ p: Part) -> String {
        if p.subrole == "AXTabButton" { return "tab" }
        return switch p.role {
        case "AXLink": "link"
        case kAXCheckBoxRole: "checkbox"
        case kAXRadioButtonRole: "option"
        case kAXPopUpButtonRole, kAXMenuButtonRole: "menu"
        case kAXMenuItemRole, kAXMenuBarItemRole: "menu item"
        case kAXTextFieldRole, kAXComboBoxRole: "text field"
        case kAXTextAreaRole: "text area"
        case "AXTab": "tab"
        case kAXDisclosureTriangleRole: "arrow"
        case kAXRowRole: "row"
        default: "button"
        }
    }

    static func isSecure(_ e: AXUIElement) -> Bool { (Buttons.value(e, kAXSubroleAttribute) as String?) == kAXSecureTextFieldSubrole }

    static func read(pid: pid_t, seconds: Double = 3) -> Page? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        // Browsers and apps made like web pages only describe themselves after being asked to.
        for a in ["AXManualAccessibility", "AXEnhancedUserInterface"] { AXUIElementSetAttributeValue(app, a as CFString, kCFBooleanTrue) }
        guard let window: AXUIElement = Buttons.value(app, kAXFocusedWindowAttribute) ?? Buttons.value(app, kAXMainWindowAttribute) else { return nil }
        var page = Page()
        page.title = Buttons.value(window, kAXTitleAttribute) ?? ""
        let end = Date().addingTimeInterval(seconds)
        // `quiet`: inside something whose words are already on its own line. `home`: whose child it is, to join up sentences.
        var stack: [(e: AXUIElement, quiet: Bool, home: Int)] = [(window, false, 0)], seen = 0, lastText = -1
        while let (e, quiet, home) = stack.popLast(), seen < 15000, page.letters < 80000, Date() < end {
            seen += 1
            let p = Part(e)
            if p.role == "AXWebArea", p.loaded == false { page.loading = true }
            func add(_ line: String) { page.lines.append(line); page.letters += line.count }
            var inside = quiet, kids = p.kids
            let isRow = p.role == kAXRowRole
            if Buttons.pressable.contains(p.role) || isRow {
                let secure = p.subrole == kAXSecureTextFieldSubrole, isField = fields.contains(p.role)
                var label = [p.title, p.about].first { !$0.isEmpty } ?? ""
                if label.isEmpty, !isField { label = inner(kids) }
                if label.isEmpty { label = [p.placeholder, p.help].first { !$0.isEmpty } ?? "" }
                label = String(label.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).prefix(isRow ? 240 : 120))
                if !label.isEmpty || isField {
                    let n = page.items.count + 1
                    page.items[n] = Item(element: e, role: p.role, label: label)
                    var line = "[\(n)] \(secure ? "password box" : kind(p))" + (label.isEmpty ? "" : " “\(label)”")
                    if isField, !secure, !p.value.isEmpty { line += " containing: " + p.value.prefix(p.role == kAXTextAreaRole ? 12000 : 300) }
                    if [kAXCheckBoxRole, kAXRadioButtonRole].contains(p.role), ["0", "1"].contains(p.value) { line += p.value == "1" ? " (on)" : " (off)" } else if p.selected { line += " (selected)" }
                    if !p.enabled { line += " (can't be used now)" }
                    add(line)
                    lastText = -1
                    inside = true
                    if isField { kids = [] }
                }
            } else if !quiet, p.role == kAXStaticTextRole || p.role == "AXHeading" || p.role == kAXImageRole {
                let words = p.role == kAXStaticTextRole ? [p.value, p.title].first { !$0.isEmpty } ?? "" : [p.title, p.about].first { !$0.isEmpty } ?? ""
                if !words.isEmpty {
                    if p.role == kAXImageRole { add("(picture: \(words.prefix(160)))"); lastText = -1 }
                    else if lastText == home, p.role == kAXStaticTextRole, let l = page.lines.last { page.lines[page.lines.count - 1] = l + " " + words; page.letters += words.count }
                    else { add(p.role == "AXHeading" ? "# " + words : words); lastText = p.role == "AXHeading" ? -1 : home }
                    inside = true
                }
            }
            // Of long lists, only the rows on the screen.
            if p.role == kAXTableRole || p.role == kAXOutlineRole, let rows: [AXUIElement] = Buttons.value(e, kAXVisibleRowsAttribute), !rows.isEmpty { kids = rows }
            let me = seen
            stack += kids.reversed().map { ($0, inside, me) }
        }
        return page
    }

    /// The words inside something that has no name of its own.
    private static func inner(_ kids: [AXUIElement], depth: Int = 0) -> String {
        guard depth < 5 else { return "" }
        var out = ""
        for k in kids.prefix(12) where out.count < 240 {
            let p = Part(k)
            let own = p.role == kAXStaticTextRole ? [p.value, p.title].first { !$0.isEmpty } ?? "" : [p.title, p.about].first { !$0.isEmpty } ?? ""
            let t = own.isEmpty ? inner(p.kids, depth: depth + 1) : own
            if !t.isEmpty { out += (out.isEmpty ? "" : " ") + t }
        }
        return out
    }

    /// What's at this spot, and its name if it has one.
    static func at(_ p: CGPoint, pid: pid_t) -> Item? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var e: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &e) == .success, var here = e else { return nil }
        for _ in 0..<4 {
            let q = Part(here)
            if Buttons.pressable.contains(q.role) {
                return Item(element: here, role: q.role, label: [q.title, q.about].first { !$0.isEmpty } ?? inner(q.kids))
            }
            guard let up: AXUIElement = Buttons.value(here, kAXParentAttribute) else { break }
            here = up
        }
        return nil
    }

    /// The name something has right now: a page can change it after it was read.
    static func nameNow(_ i: Item) -> String {
        let p = Part(i.element)
        if let own = [p.title, p.about].first(where: { !$0.isEmpty }) { return own }
        let t = fields.contains(p.role) ? "" : inner(p.kids)
        return t.isEmpty ? [p.placeholder, p.help].first { !$0.isEmpty } ?? "" : t
    }

    /// Whether the box you're typing in is for searching, where Return only looks something up.
    static func inSearchBox(_ pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        guard let f: AXUIElement = Buttons.value(app, kAXFocusedUIElementAttribute) else { return false }
        let p = Part(f)
        return fields.contains(p.role) && isSearch(subrole: p.subrole, label: [p.title, p.about, p.placeholder].joined(separator: " "))
    }

    static func isSearch(subrole: String, label: String) -> Bool {
        subrole == kAXSearchFieldSubrole || label.range(of: #"^\W*(search|find|address and search|smart search)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
