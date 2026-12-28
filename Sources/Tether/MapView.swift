import SwiftUI

/// "What Tether knows about you": a force-directed map. You in the middle, categories around you,
/// and everything Tether learned hanging off them, linked to each other where it found a connection.
struct MapView: View {
    @ObservedObject var memory: MemoryEngine
    @StateObject private var sim = GraphSim()
    @ObservedObject private var look = Look.shared
    @State private var selected: String?
    @State private var search = ""
    @State private var note = ""
    /// The note (or the name) being corrected.
    enum Editing: Equatable { case name, note(String) }
    @State private var editing: Editing?
    @State private var nameTaken: String?
    @Environment(\.sky) private var sky
    // Moving around the map: `pan` shifts it, `zoom` spreads it out. A point p in the map sits at center + pan + p * zoom.
    @State private var pan: CGSize = .zero
    @State private var panAtDragStart: CGSize?
    @State private var zoom: CGFloat = 1
    @State private var zoomAtPinchStart: CGFloat?
    private static let zoomRange: ClosedRange<CGFloat> = 0.3...4

    init(memory: MemoryEngine, selected: String? = nil, editing: Editing? = nil) {
        self.memory = memory
        _selected = State(initialValue: selected)
        _editing = State(initialValue: editing)
    }

    /// Text you haven't saved yet, by the thing it's about.
    @State private var drafts: [String: String] = [:]

    var body: some View {
        HStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                graph
                VStack(alignment: .leading, spacing: 4) {
                    Text("What Tether knows about you").font(.system(size: 26, design: .serif))
                    Text("\(memory.nodes.count) things · \(memory.candidates.count) more it isn't sure about yet · learned on this Mac only")
                        .font(.caption).foregroundStyle(sky.soft)
                }
                .padding(16)
            }
            sidebar.frame(width: 280).frame(maxHeight: .infinity, alignment: .top).background(sky.card, in: .rect(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(sky.cardEdge)).padding(.trailing, 20).padding(.bottom, Companion.room).padding(.top, 6)
        }
        .frame(minWidth: 760, minHeight: 500)
        .onAppear { sim.load(memory.nodes) }
        .onChange(of: memory.nodes.mapValues { [$0.name, $0.category.rawValue] }) { sim.load(memory.nodes) }
        .onChange(of: selected) { old, new in
            // What you were typing is still there when you come back.
            if let old { drafts[old + "|+"] = note.isEmpty ? nil : note }
            editing = nil; note = new.flatMap { drafts[$0 + "|+"] } ?? ""
        }
        .onChange(of: editing) { if editing != .name { nameTaken = nil } }
        .onChange(of: look.colorHex) { sim.load(memory.nodes) }
    }

    // MARK: Graph

    var graph: some View {
        GeometryReader { geo in
            let center = CGPoint(x: geo.size.width / 2 + pan.width, y: geo.size.height / 2 + pan.height)
            let screen = { (p: CGPoint) in center + p * zoom }
            ZStack {
                // Empty space: drag to move the map, double-click to bring everything back into view.
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 2).onChanged { v in
                        let start = panAtDragStart ?? pan
                        panAtDragStart = start
                        pan = CGSize(width: start.width + v.translation.width, height: start.height + v.translation.height)
                    }.onEnded { _ in panAtDragStart = nil })
                    .onTapGesture(count: 2) { fit(in: geo.size) }
                    .onTapGesture { withAnimation(.snappy) { selected = nil } }
                Canvas { ctx, _ in
                    for edge in sim.edges {
                        guard let a = sim.positions[edge.0], let b = sim.positions[edge.1] else { continue }
                        var path = Path()
                        path.move(to: screen(a))
                        path.addLine(to: screen(b))
                        let highlighted = selected != nil && (edge.0 == selected || edge.1 == selected)
                        ctx.stroke(path, with: .color(sky.ink.opacity(highlighted ? 0.6 : 0.2)),
                                   lineWidth: highlighted ? 1.6 : 1)
                    }
                }
                .allowsHitTesting(false)
                ForEach(sim.items) { item in
                    if let p = sim.positions[item.id] {
                        NodeDot(item: item, selected: selected == item.id, dimmed: !matches(item))
                            .position(screen(p))
                            .onTapGesture { withAnimation(.snappy) { selected = item.id } }
                            .gesture(DragGesture().onChanged { v in
                                sim.drag(item.id, to: (v.location - center) * (1 / zoom))
                            }.onEnded { _ in sim.release(item.id) })
                    }
                }
            }
            .clipped()
            // Trackpad pinch zooms around the middle of the pinch.
            .gesture(MagnifyGesture().onChanged { v in
                let start = zoomAtPinchStart ?? zoom
                zoomAtPinchStart = start
                setZoom(start * v.magnification, around: v.startLocation, in: geo.size)
            }.onEnded { _ in zoomAtPinchStart = nil })
            // Two-finger scroll or the mouse wheel moves the map; with ⌘ held it zooms.
            .background(ScrollCatcher { dx, dy, zoomInstead, location in
                if zoomInstead {
                    setZoom(zoom * exp(dy / 200), around: location, in: geo.size)
                } else {
                    pan = CGSize(width: pan.width + dx, height: pan.height + dy)
                }
            })
            .overlay(alignment: .bottomLeading) { mapControls(geo.size) }
        }
    }

    func mapControls(_ size: CGSize) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                Button { setZoom(zoom / 1.3, around: nil, in: size, animated: true) } label: {
                    Image(systemName: "minus").frame(width: 26, height: 24)
                }
                .help("Zoom out")
                Button { setZoom(zoom * 1.3, around: nil, in: size, animated: true) } label: {
                    Image(systemName: "plus").frame(width: 26, height: 24)
                }
                .help("Zoom in")
                Button { fit(in: size) } label: {
                    Image(systemName: "arrow.up.left.and.down.right.magnifyingglass").frame(width: 26, height: 24)
                }
                .help("Show everything")
            }
            .buttonStyle(.plain)
            .padding(4)
            .glassEffect(.regular, in: .capsule)
            Text("Drag or scroll to move · pinch or ⌘-scroll to zoom")
                .font(.caption).foregroundStyle(sky.soft)
        }
        .padding(14)
    }

    /// Zooms so the point under `anchor` (a spot in the view; nil = the middle) stays put.
    func setZoom(_ z: CGFloat, around anchor: CGPoint?, in size: CGSize, animated: Bool = false) {
        let new = min(max(z, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        let middle = CGPoint(x: size.width / 2, y: size.height / 2)
        let a = anchor ?? middle
        // The map point under the anchor before zooming…
        let mapPoint = (a - middle - CGPoint(x: pan.width, y: pan.height)) * (1 / zoom)
        // …is moved back under the anchor after.
        let newPan = a - middle - mapPoint * new
        let change = {
            zoom = new
            pan = CGSize(width: newPan.x, height: newPan.y)
        }
        if animated { withAnimation(.snappy, change) } else { change() }
    }

    /// Centers the map and zooms so every dot fits in view.
    func fit(in size: CGSize) {
        let points = Array(sim.positions.values)
        guard !points.isEmpty else { return }
        let minX = points.map(\.x).min()!, maxX = points.map(\.x).max()!
        let minY = points.map(\.y).min()!, maxY = points.map(\.y).max()!
        let w = max(maxX - minX, 1), h = max(maxY - minY, 1)
        let z = min((size.width - 160) / w, (size.height - 160) / h)
        let new = min(max(z, Self.zoomRange.lowerBound), 1.6)
        withAnimation(.snappy) {
            zoom = new
            pan = CGSize(width: -(minX + maxX) / 2 * new, height: -(minY + maxY) / 2 * new)
        }
    }

    func matches(_ item: GraphSim.Item) -> Bool {
        search.isEmpty || item.label.localizedCaseInsensitiveContains(search)
    }

    // MARK: Sidebar

    var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Search, or add something new", text: $search).textFieldStyle(.roundedBorder)
                .onSubmit {
                    let q = search.trimmingCharacters(in: .whitespaces)
                    guard !q.isEmpty else { return }
                    selected = memory.nodes.values.first { $0.name.localizedCaseInsensitiveContains(q) }?.key ?? memory.add(q)
                    search = ""
                }
            if let key = selected, let node = memory.nodes[key] {
                detail(node)
            } else if let key = selected, let cat = MemoryCategory(rawValue: key.replacingOccurrences(of: "cat:", with: "")) {
                categoryList(cat)
            } else {
                Text("Recently learned").font(.headline)
                if recent.isEmpty {
                    Text("Tether is picky: something has to come up on at least two different days before it shows here. You can also add things yourself above.")
                        .font(.callout).foregroundStyle(sky.soft)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(recent, id: \.self) { f in
                            Text("• " + f).font(.callout)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            if let c = memory.lastChange { undoLine(c.words) { memory.undoChange() } }
            ForEach(memory.moved) { m in
                if m.asking {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(m.words).font(.callout).fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 6) {
                            Button("Move them") { withAnimation(.snappy) { memory.answer(m, yes: true) } }.buttonStyle(PillButton(main: true, small: true))
                            Button("Leave them") { withAnimation(.snappy) { memory.answer(m, yes: false) } }.buttonStyle(PillButton(small: true))
                        }
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading).background(sky.pill, in: .rect(cornerRadius: 12, style: .continuous))
                } else {
                    undoLine(m.words) { memory.undoMoved(m) }
                        .task { try? await Task.sleep(for: .seconds(30)); if !Task.isCancelled { memory.dismiss(m) } }
                }
            }
        }
        .padding(16)
    }

    func undoLine(_ words: String, _ undo: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(words).font(.callout).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            Button("Undo") { withAnimation(.snappy) { undo() } }.buttonStyle(PillButton(small: true)).accessibilityLabel("Undo: \(words)")
        }
        .padding(10).background(sky.pill, in: .rect(cornerRadius: 12, style: .continuous))
    }

    /// Newest facts, including ones learned before Tether last restarted.
    var recent: [String] {
        if !memory.recentlyLearned.isEmpty { return memory.recentlyLearned }
        return memory.nodes.values.sorted { $0.lastSeen > $1.lastSeen }.compactMap(\.facts.last).prefix(12).map { $0 }
    }

    func detail(_ node: MemoryNode) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Circle().fill(GraphSim.color(node.category)).frame(width: 10, height: 10)
                if editing == .name {
                    EditField(text: drafts[node.key + "|name"] ?? node.name, label: "Name", typed: { drafts[node.key + "|name"] = $0 }) { t in
                        nameTaken = memory.rename(node.key, to: t)
                        if nameTaken == nil { drafts[node.key + "|name"] = nil; editing = nil }
                    } cancel: { drafts[node.key + "|name"] = nil; editing = nil }
                } else {
                    Button { editing = .name } label: {
                        HStack(spacing: 6) {
                            Text(node.name).font(.title3.weight(.semibold)).multilineTextAlignment(.leading)
                            Image(systemName: "pencil").font(.caption).foregroundStyle(sky.soft)
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help("Rename").accessibilityLabel("Rename \(node.name)")
                }
            }
            if editing == .name, let nameTaken { Text(nameTaken).font(.caption) }
            HStack(spacing: 6) {
                Picker("", selection: Binding(get: { node.category }, set: { memory.setCategory(node.key, $0) })) {
                    ForEach(MemoryCategory.allCases, id: \.self) { Text(GraphSim.title($0)).tag($0) }
                }
                .labelsHidden().fixedSize().controlSize(.small)
                Text(node.byUser == true ? "you added or changed this" : "seen on \((node.days?.count ?? 1) == 1 ? "1 day" : "\(node.days?.count ?? 1) days") · since \(node.firstSeen.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption).foregroundStyle(sky.soft)
            }
            TextField("Add a note about \(node.name)…", text: $note)
                .textFieldStyle(.roundedBorder).controlSize(.small)
                .onSubmit { memory.addNote(node.key, note); note = "" }
            if !node.facts.isEmpty { Text("Something wrong? Click a note to fix it.").font(.caption).foregroundStyle(sky.soft) }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(node.facts, id: \.self) { noteRow(node, $0) }
                    if !node.related.isEmpty {
                        Text("Connected to").font(.caption.weight(.semibold)).foregroundStyle(sky.soft).padding(.top, 6)
                        ForEach(node.related, id: \.self) { r in
                            Button(memory.nodes[r]?.name ?? r) { selected = r }.buttonStyle(.link)
                        }
                    }
                }
            }
            Button("Forget this", role: .destructive) {
                memory.forget(node.key)
                selected = nil
            }
            .controlSize(.small)
        }
    }

    @ViewBuilder func noteRow(_ node: MemoryNode, _ fact: String) -> some View {
        if editing == .note(fact) {
            let draft = node.key + "|" + fact
            EditField(text: drafts[draft] ?? fact, label: "Note", typed: { drafts[draft] = $0 }) { t in drafts[draft] = nil; editing = nil; memory.fixNote(node.key, fact, to: t) } cancel: { drafts[draft] = nil; editing = nil }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Button { editing = .note(fact) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("• " + fact).font(.callout).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "pencil").font(.caption).foregroundStyle(sky.soft)
                    }.contentShape(Rectangle())
                }
                .help("Fix this note").accessibilityLabel("Edit note: \(fact)")
                Button { withAnimation(.snappy) { _ = memory.fixNote(node.key, fact, to: nil) } } label: {
                    Image(systemName: "trash").font(.caption).foregroundStyle(sky.soft).contentShape(Rectangle())
                }
                .help("Delete this note").accessibilityLabel("Delete note: \(fact)")
            }
            .buttonStyle(.plain)
        }
    }

    func categoryList(_ cat: MemoryCategory) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(GraphSim.title(cat)).font(.title3.weight(.semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(memory.nodes.values.filter { $0.category == cat }.sorted { $0.mentions > $1.mentions }) { n in
                        Button(n.name) { selected = n.key }.buttonStyle(.link)
                    }
                }
            }
        }
    }
}

/// A line of text being corrected: Return saves, Esc cancels.
struct EditField: View {
    @State var text: String
    let label: String
    var typed: (String) -> Void = { _ in }
    let save: (String) -> Void
    let cancel: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(label, text: $text, axis: .vertical).textFieldStyle(.roundedBorder).labelsHidden().lineLimit(1...6)
                .focused($focused).onSubmit { save(text) }.accessibilityLabel(label)
            HStack(spacing: 6) {
                Button("Save") { save(text) }.buttonStyle(PillButton(main: true, small: true)).keyboardShortcut(.defaultAction)
                Button("Cancel") { cancel() }.buttonStyle(PillButton(small: true)).keyboardShortcut(.cancelAction)
            }
        }
        .onAppear { focused = true }
        .onChange(of: text) { typed(text) }
        .onExitCommand { cancel() }
    }
}

struct NodeDot: View {
    let item: GraphSim.Item
    let selected: Bool
    let dimmed: Bool

    var body: some View {
        VStack(spacing: 3) {
            Circle()
                .fill(item.color.gradient)
                .frame(width: item.size, height: item.size)
                .overlay { if item.kind == .me { Circle().fill(.white.opacity(0.94)).padding(3); Image(nsImage: Look.shared.picture(size: 29)) } }
                .overlay(Circle().strokeBorder(.white.opacity(selected ? 0.9 : 0.25), lineWidth: selected ? 2.5 : 1))
                .shadow(color: item.color.opacity(selected ? 0.6 : 0.25), radius: selected ? 10 : 4)
            Text(item.label)
                .font(.system(size: item.kind == .node ? 11 : 12, weight: item.kind == .node ? .regular : .semibold))
                .lineLimit(1)
                .fixedSize()
        }
        .opacity(dimmed ? 0.2 : 1)
        .contentShape(Rectangle())
    }
}

// MARK: - Simulation

@MainActor
final class GraphSim: ObservableObject {
    enum Kind { case me, category, node }
    struct Item: Identifiable {
        let id: String
        let label: String
        let kind: Kind
        let color: Color
        let size: CGFloat
    }

    @Published var positions: [String: CGPoint] = [:]
    private(set) var items: [Item] = []
    private(set) var edges: [(String, String)] = []
    private var velocity: [String: CGPoint] = [:]
    private var pinned: Set<String> = ["me"]
    private var timer: Timer?
    private var ticks = 0

    static func color(_ c: MemoryCategory) -> Color {
        // Shades of your colour once you've picked one.
        let all = MemoryCategory.allCases
        if let i = all.firstIndex(of: c), let mine = Look.shared.shade(i, of: all.count) { return mine }
        return switch c {
        case .person: .pink
        case .school: .blue
        case .project: .orange
        case .interest: .purple
        case .goal: .green
        case .habit: .teal
        case .place: .brown
        case .tool: .gray
        }
    }

    static func title(_ c: MemoryCategory) -> String {
        switch c {
        case .person: "People"
        case .school: "School"
        case .project: "Projects"
        case .interest: "Interests"
        case .goal: "Goals"
        case .habit: "Habits"
        case .place: "Places"
        case .tool: "Tools"
        }
    }

    func load(_ nodes: [String: MemoryNode]) {
        var items = [Item(id: "me", label: "You", kind: .me, color: Look.shared.color, size: 44)]
        var edges: [(String, String)] = []
        let used = Set(nodes.values.map(\.category))
        for (i, cat) in MemoryCategory.allCases.enumerated() where used.contains(cat) {
            let id = "cat:\(cat.rawValue)"
            items.append(Item(id: id, label: Self.title(cat), kind: .category, color: Self.color(cat), size: 20))
            edges.append(("me", id))
            if positions[id] == nil {
                let a = Double(i) / Double(MemoryCategory.allCases.count) * 2 * .pi
                positions[id] = CGPoint(x: cos(a) * 170, y: sin(a) * 170)
            }
        }
        for n in nodes.values {
            let size = min(22, 9 + CGFloat(n.mentions) * 1.5)
            items.append(Item(id: n.key, label: n.name, kind: .node, color: Self.color(n.category), size: size))
            edges.append(("cat:\(n.category.rawValue)", n.key))
            for r in n.related where nodes[r] != nil && n.key < r { edges.append((n.key, r)) }
            if positions[n.key] == nil {
                let base = positions["cat:\(n.category.rawValue)"] ?? .zero
                positions[n.key] = base + CGPoint(x: .random(in: -60...60), y: .random(in: -60...60))
            }
        }
        positions["me"] = .zero
        self.items = items
        self.edges = edges
        ticks = 0
        run()
    }

    func drag(_ id: String, to p: CGPoint) {
        pinned.insert(id)
        positions[id] = p
        velocity[id] = .zero
        if timer == nil { ticks = 0; run() }
    }

    func release(_ id: String) {
        if id != "me" { pinned.remove(id) }
        ticks = 0
        run()
    }

    private func run() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.step() }
        }
    }

    /// Springs along edges, repulsion between all nodes, a little pull toward the middle.
    private func step() {
        ticks += 1
        var force: [String: CGPoint] = [:]
        let ids = items.map(\.id)
        for i in 0..<ids.count {
            for j in (i + 1)..<ids.count {
                guard let a = positions[ids[i]], let b = positions[ids[j]] else { continue }
                var d = a - b
                var dist = max(8, d.length)
                if dist < 0.01 { d = CGPoint(x: 1, y: 0); dist = 1 }
                let push = d * (2600 / (dist * dist * dist))
                force[ids[i], default: .zero] = force[ids[i], default: .zero] + push
                force[ids[j], default: .zero] = force[ids[j], default: .zero] - push
            }
        }
        for (a, b) in edges {
            guard let pa = positions[a], let pb = positions[b] else { continue }
            let rest: CGFloat = a == "me" ? 160 : 85
            let d = pb - pa
            let dist = max(1, d.length)
            let pull = d * ((dist - rest) / dist * 0.04)
            force[a, default: .zero] = force[a, default: .zero] + pull
            force[b, default: .zero] = force[b, default: .zero] - pull
        }
        var energy: CGFloat = 0
        for id in ids where !pinned.contains(id) {
            guard let p = positions[id] else { continue }
            let f = (force[id] ?? .zero) - p * 0.004
            let v = ((velocity[id] ?? .zero) + f) * 0.82
            velocity[id] = v
            positions[id] = p + v
            energy += v.length
        }
        if ticks > 600 || (ticks > 60 && energy < 0.3) {
            timer?.invalidate()
            timer = nil
        }
    }
}

extension CGPoint {
    static func + (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x + b.x, y: a.y + b.y) }
    static func - (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x - b.x, y: a.y - b.y) }
    static func * (a: CGPoint, k: CGFloat) -> CGPoint { CGPoint(x: a.x * k, y: a.y * k) }
    var length: CGFloat { (x * x + y * y).squareRoot() }
}

/// Catches two-finger scrolls and mouse-wheel turns over the map (SwiftUI has no scroll handler for a
/// view that isn't a ScrollView). Reports the movement, whether ⌘ was held, and where the pointer is.
struct ScrollCatcher: NSViewRepresentable {
    var onScroll: (_ dx: CGFloat, _ dy: CGFloat, _ zoom: Bool, _ location: CGPoint) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let v = CatcherView()
        v.onScroll = onScroll
        return v
    }

    func updateNSView(_ view: CatcherView, context: Context) { view.onScroll = onScroll }

    static func dismantleNSView(_ view: CatcherView, coordinator: ()) { view.stop() }

    final class CatcherView: NSView {
        var onScroll: ((CGFloat, CGFloat, Bool, CGPoint) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let window = self.window, event.window === window || event.window == nil else { return event }
                let inWindow = event.window != nil ? event.locationInWindow : window.convertPoint(fromScreen: NSEvent.mouseLocation)
                let p = self.convert(inWindow, from: nil)
                guard self.bounds.contains(p) else { return event }
                // A mouse wheel moves in lines; a trackpad in points.
                let k: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
                let flipped = CGPoint(x: p.x, y: self.isFlipped ? p.y : self.bounds.height - p.y)
                self.onScroll?(event.scrollingDeltaX * k, event.scrollingDeltaY * k,
                               event.modifierFlags.contains(.command), flipped)
                return nil
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
