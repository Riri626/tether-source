import Foundation

/// Names what you're working on. What a page is about isn't what you're doing: an essay about a song is an essay, and a
/// practice test with a passage on ants is a practice test. So the document or page name comes first, and the AI's word
/// for the subject is used only where there is no name, and only if all of it is really on the screen.
enum WorkName {
    enum Kind: String { case document, slides, spreadsheet, notes, pdf }

    private static let apps: [String: Kind] = [
        "com.microsoft.Word": .document, "com.apple.iWork.Pages": .document, "com.apple.Pages": .document, "com.apple.TextEdit": .document,
        "com.google.GoogleDocs": .document, "com.literatureandlatte.scrivener3": .document, "org.libreoffice.script": .document, "pro.writer.mac": .document,
        "com.microsoft.Powerpoint": .slides, "com.apple.iWork.Keynote": .slides, "com.apple.Keynote": .slides,
        "com.microsoft.Excel": .spreadsheet, "com.apple.iWork.Numbers": .spreadsheet, "com.apple.Numbers": .spreadsheet,
        "com.apple.Notes": .notes, "md.obsidian": .notes, "notion.id": .notes, "com.microsoft.onenote.mac": .notes, "net.shinyfrog.bear": .notes,
        "com.goodnotesapp.x": .notes, "com.apple.Preview": .pdf, "com.adobe.Reader": .pdf, "net.sourceforge.skim-app.skim": .pdf,
    ]
    private static let pages: [(String, Kind)] = [
        ("docs.google.com/document/", .document), ("docs.google.com/presentation/", .slides), ("docs.google.com/spreadsheets/", .spreadsheet),
        ("overleaf.com/project/", .document), ("notion.so/", .notes), ("onenote.com/", .notes), ("word.cloud.microsoft/", .document),
        ("canva.com/design/", .slides), ("quip.com/", .document),
    ]

    /// What kind of document is in front, if it is one.
    static func kind(_ snap: ActivitySnapshot) -> Kind? {
        if let k = snap.bundleID.flatMap({ apps[$0] }) { return k }
        guard let u = snap.url?.lowercased() else { return nil }
        guard let k = pages.first(where: { u.contains("://" + $0.0) || u.contains("." + $0.0) })?.1 else { return nil }
        // The list of your files isn't a document.
        return u.contains("docs.google.com/") && !u.contains("/d/") ? nil : k
    }

    /// Writing and editing are work, whatever the text is about.
    static func isWriting(_ snap: ActivitySnapshot) -> Bool { kind(snap).map { $0 != .pdf } ?? false }

    /// One line for the AI, so it doesn't take the subject for the activity.
    static func hint(_ snap: ActivitySnapshot) -> String? {
        switch kind(snap) {
        case .document?: "This is a document the user is writing or reading. Its subject is not what the user is doing."
        case .slides?: "These are slides the user is making or reading. Their subject is not what the user is doing."
        case .spreadsheet?: "This is a spreadsheet the user is working in."
        case .notes?: "These are notes the user is writing or reading. Their subject is not what the user is doing."
        case .pdf?: "This is a file the user is reading. Its subject is not what the user is doing."
        case nil: nil
        }
    }

    static func pick(_ snap: ActivitySnapshot, text: String, topic: String?) -> String? {
        if let k = kind(snap) {
            if let name = documentName(snap.windowTitle, app: snap.appName) {
                if name.split(separator: " ").count <= 6 { return name }
                if let topic, all(of: topic, in: name) { return topic }
                return short(name)
            }
            switch k {
            case .document: return "your document"
            case .slides: return "your slides"
            case .spreadsheet: return "your spreadsheet"
            case .notes: return "your notes"
            case .pdf: return "your reading"
            }
        }
        let said = topic.flatMap { all(of: $0, in: snap.oneLine + "\n" + text) ? $0 : nil }
        // Code, design and other apps: their titles are file names, so what's on the screen says more.
        guard snap.url != nil else { return said ?? FocusEngine.titleTopic(snap) }
        if let title = FocusEngine.titleTopic(snap) {
            if let said, all(of: said, in: snap.windowTitle ?? "") { return said }
            return title
        }
        return isQuestions(text) ? "your practice questions" : said
    }

    /// "History essay.docx - Saved to my Mac" → "History essay". Nil if it has no name yet.
    static func documentName(_ title: String?, app: String) -> String? {
        guard var t = ContextDetection.normalize(title), !t.contains("://") else { return nil }
        for cut in [" - Google Docs", " - Google Slides", " - Google Sheets", " - Google Chrome", " - Overleaf", " - Obsidian", " | Notion", " - Canva",
                    " - Microsoft", " - Word", " - Excel", " - PowerPoint", " - OneNote", " - Saved", " — Saved", " – Saved", " — Edited", " – Edited", " - Edited", " — Locked", " – Page ", " — Page "] {
            if let r = t.range(of: cut, options: .caseInsensitive) { t = String(t[..<r.lowerBound]) }
        }
        t = t.replacingOccurrences(of: #"\.(docx?|pages|pdf|txt|rtfd?|md|pptx?|key|xlsx?|numbers|odt|tex)\b.*$"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”.-–—:|")))
        let low = t.lowercased()
        let none = ["", "google docs", "google slides", "google sheets", "notes", "all notes", "notion", "word", "document", "presentation", "spreadsheet", "new note", "new page", "book", "home", app.lowercased()]
        guard t.count >= 2, !none.contains(low),
              low.range(of: #"^(untitled|(document|presentation|workbook|book|spreadsheet) ?\d+$|blank)"#, options: .regularExpression) == nil,
              low.range(of: #"^(notes|all icloud|icloud)\b.*\d+ notes?$"#, options: .regularExpression) == nil else { return nil }
        return t
    }

    private static func short(_ name: String) -> String {
        name.split(separator: " ").prefix(6).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " :-–—,|"))
    }

    /// Every telling word of it is there, not just one.
    static func all(of topic: String, in text: String) -> Bool {
        func words(_ s: String) -> Set<String> { Set(s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 2 }) }
        let key = words(topic).subtracting(FocusEngine.genericWords)
        return !key.isEmpty && key.isSubset(of: words(text))
    }

    /// A test or quiz: numbered questions, or answers to pick from.
    static func isQuestions(_ text: String) -> Bool {
        func count(_ p: String) -> Int { (try? NSRegularExpression(pattern: p, options: [.anchorsMatchLines, .caseInsensitive]))?.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text)) ?? 0 }
        return count(#"\bquestion \d+\b"#) >= 2 || count(#"\bquestion \d+ (of|/) \d+"#) >= 1 || count(#"^\s*\(?[A-DF-J][.)]\s"#) >= 4
            || (count(#"^\s*[A-DF-J][.)]?\s"#) >= 3 && count(#"^\s*\d{1,2}[.)]\s"#) >= 1)
    }
}
