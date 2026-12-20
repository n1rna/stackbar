// StackBar — shows the windows of the focused AeroSpace workspace as a numbered
// strip in the top-left corner, in AeroSpace's tree (DFS) order, highlights the
// focused one, and lets you jump.
//
//   stackbar [--always]      run the overlay (daemon); --always also shows it for tiles
//   stackbar focus <N>       focus the Nth window shown in the strip (1-based)
//   stackbar next | prev     focus the next / previous window in the strip
//   stackbar dump            print the tracked order of every workspace (debug)
//
// AeroSpace's CLI never reveals the tree order (list-windows sorts by app name), so
// StackBar replays AeroSpace's own rules (Sources/AppBundle, v0.21.3) on its event stream:
//   * new / re-tiled window  -> inserted right after the workspace's MRU window
//                               (unbindAndGetBindingDataForNewTilingWindow), becomes MRU
//   * move-node-to-workspace -> appended at the end of the target workspace (INDEX_BIND_LAST)
//   * `move <dir>` binding   -> swap with neighbour; at the edge / across orientation an
//                               implicit container makes it first (left/up) or last (right/down)
//   * focus                  -> only marks MRU (TreeNode.markAsMostRecentChild)
// and corrects itself from the accordion frames (layoutAccordion), which reveal the first
// window, the last window and the MRU window's two neighbours.

import AppKit

let aerospacePath = ["/opt/homebrew/bin/aerospace", "/usr/local/bin/aerospace"]
    .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "aerospace"
let commandNotification = Notification.Name("dev.stackbar.command")
let dumpNotification = Notification.Name("dev.stackbar.dump")
let showAlways = CommandLine.arguments.contains("--always")   // also show for tiles layouts
let pinned = CommandLine.arguments.contains("--pinned")       // show permanently, not only while ⌥ is held
let holdDelay: TimeInterval = 0.15                             // ⌥ must be held this long (quick alt-shortcuts don't flash it)
let stateURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/StackBar/state.json")

@discardableResult
func aerospace(_ args: [String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: aerospacePath)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

// MARK: - Client mode

let cliArgs = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("--") }
if let cmd = cliArgs.first, ["focus", "next", "prev"].contains(cmd) {
    DistributedNotificationCenter.default().postNotificationName(
        commandNotification, object: cliArgs.joined(separator: " "), userInfo: nil, deliverImmediately: true)
    exit(0)
}
if cliArgs.first == "verify" {
    // Debug: read the true DFS order by focusing each tiled window by --dfs-index (this
    // flickers), restore focus, and compare with what the daemon tracked.
    func q(_ a: [String]) -> String { aerospace(a).trimmingCharacters(in: .whitespacesAndNewlines) }
    let ws = q(["list-workspaces", "--focused"])
    let orig = q(["list-windows", "--focused", "--format", "%{window-id}"])
    let names = Dictionary(uniqueKeysWithValues: q(["list-windows", "--workspace", ws, "--format", "%{window-id}|%{app-name}|%{window-layout}"])
        .split(separator: "\n").map { $0.split(separator: "|").map(String.init) }.map { ($0[0], ($0[1], $0[2])) })
    let n = names.values.filter { $0.1.hasSuffix("tiles") || $0.1.hasSuffix("accordion") }.count
    var truth: [String] = []
    for i in 0..<n {
        aerospace(["focus", "--dfs-index", String(i)])
        truth.append(q(["list-windows", "--focused", "--format", "%{window-id}"]))
    }
    if !orig.isEmpty { aerospace(["focus", "--window-id", orig]) }
    Thread.sleep(forTimeInterval: 0.5)
    struct S: Decodable { struct W: Decodable { let order: [Int] }; let wss: [String: W] }
    let tracked = (try? Data(contentsOf: stateURL)).flatMap { try? JSONDecoder().decode(S.self, from: $0) }?
        .wss[ws]?.order.map(String.init) ?? []
    func show(_ ids: [String]) -> String { ids.map { names[$0]?.0 ?? $0 }.joined(separator: " → ") }
    print("workspace: \(ws)")
    print("aerospace: \(show(truth))")
    print("stackbar:  \(show(tracked))")
    print(truth == tracked ? "MATCH" : "MISMATCH")
    exit(truth == tracked ? 0 : 1)
}
if cliArgs.first == "dump" {
    print((try? String(contentsOf: stateURL, encoding: .utf8)) ?? "no state yet")
    exit(0)
}

// MARK: - Model

struct Win {
    let id: Int
    let app: String
    let title: String
    let layout: String      // parent container layout: h_accordion, v_tiles, floating, ...
    let rootLayout: String  // workspace root container layout
    let workspace: String
    let wsFocused: Bool
    let screen: Int         // 1-based index into NSScreen.screens
    let pid: Int
    var isTiled: Bool { layout.hasSuffix("tiles") || layout.hasSuffix("accordion") }
}

struct WS: Codable {
    var order: [Int] = []  // tiled windows in DFS order
    var mru: [Int] = []    // last = most recent
    var mruTop: Int? { mru.last }
    mutating func touch(_ id: Int) { mru.removeAll { $0 == id }; mru.append(id) }
    mutating func remove(_ id: Int) { order.removeAll { $0 == id }; mru.removeAll { $0 == id } }
    mutating func insertAfterMRU(_ id: Int) {
        if let m = mruTop, let i = order.firstIndex(of: m) { order.insert(id, at: i + 1) } else { order.append(id) }
        touch(id)
    }
    mutating func append(_ id: Int) { order.append(id); touch(id) }
    mutating func move(_ id: Int, to index: Int) {
        guard let i = order.firstIndex(of: id) else { return }
        order.remove(at: i)
        order.insert(id, at: max(0, min(index, order.count)))
    }
}

struct Saved: Codable { var wss: [String: WS]; var wsOf: [String: String] }

final class Model {
    var wss: [String: WS] = [:]
    var wsOf: [Int: String] = [:]  // last known workspace of every window (tiled or not)
    var focusedId: Int?
    var lastFrameSig: [String: String] = [:]

    func load() {
        guard let data = try? Data(contentsOf: stateURL),
              let s = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        wss = s.wss
        wsOf = Dictionary(uniqueKeysWithValues: s.wsOf.compactMap { k, v in Int(k).map { ($0, v) } })
    }

    func save() {
        let s = Saved(wss: wss, wsOf: Dictionary(uniqueKeysWithValues: wsOf.map { (String($0), $1) }))
        try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: stateURL) }
    }

    // --- events --------------------------------------------------------------

    func focusChanged(_ id: Int?, _ ws: String) {
        focusedId = id
        if let id, wss[ws]?.order.contains(id) == true { wss[ws]?.touch(id) }
    }

    func windowDetected(_ id: Int, _ ws: String) {
        guard wsOf[id] == nil else { return }
        wss[ws, default: WS()].insertAfterMRU(id)
        wsOf[id] = ws
    }

    /// `move <dir>` on the focused tiled window (MoveCommand.swift).
    func move(_ dir: String, createImplicitContainer: Bool, rootLayout: String) {
        guard let id = focusedId, let ws = wsOf[id], var w = wss[ws], let i = w.order.firstIndex(of: id) else { return }
        let horizontalMove = dir == "left" || dir == "right"
        let horizontalRoot = rootLayout.hasPrefix("h_")
        let back = dir == "left" || dir == "up"
        let j = i + (back ? -1 : 1)
        if horizontalMove == horizontalRoot && w.order.indices.contains(j) {
            w.order.swapAt(i, j)
        } else if createImplicitContainer {
            w.move(id, to: back ? 0 : w.order.count)
        }
        w.touch(id)
        wss[ws] = w
    }

    // --- reconcile with the real window list ------------------------------------

    func reconcile(_ wins: [Win], frames: [Int: CGRect], padding: CGFloat) {
        let tiled = wins.filter(\.isTiled)
        let alive = Set(wins.map(\.id))

        // Closed windows, and windows that left the tiling tree (floating, minimized, ...).
        let tiledIn = Dictionary(uniqueKeysWithValues: tiled.map { ($0.id, $0.workspace) })
        for name in wss.keys {
            for id in wss[name]!.order where tiledIn[id] != name {
                wss[name]!.remove(id)
            }
        }
        wsOf = wsOf.filter { alive.contains($0.key) }

        // Workspaces we have never seen get seeded from frames as a whole.
        let byWs = Dictionary(grouping: tiled, by: \.workspace)
        for (name, ws) in byWs where (wss[name]?.order.isEmpty ?? true) && ws.count > 0 {
            if wss[name]?.order.isEmpty ?? true, ws.allSatisfy({ wsOf[$0.id] == nil || wsOf[$0.id] == name }) {
                wss[name] = seed(ws, frames: frames)
            }
        }

        for w in tiled where !(wss[w.workspace]?.order.contains(w.id) ?? false) {
            if let prev = wsOf[w.id], prev != w.workspace {
                wss[w.workspace, default: WS()].append(w.id)          // move-node-to-workspace
            } else {
                wss[w.workspace, default: WS()].insertAfterMRU(w.id)  // new / re-tiled window
            }
        }
        for w in wins { wsOf[w.id] = w.workspace }
        wss = wss.filter { !$0.value.order.isEmpty }

        // Self-correct from the accordion layout of visible flat workspaces.
        for (name, ws) in byWs { correctFromFrames(name, ws, frames: frames, padding: padding) }
    }

    private func seed(_ ws: [Win], frames: [Int: CGRect]) -> WS {
        let horizontal = ws.first?.rootLayout.hasPrefix("h_") ?? true
        func key(_ w: Win) -> (CGFloat, CGFloat, String) {
            guard let f = frames[w.id] else { return (.greatestFiniteMagnitude, 0, w.app) }
            return horizontal ? (f.minX, f.width, w.app) : (f.minY, f.height, w.app)
        }
        var s = WS()
        s.order = ws.sorted { key($0) < key($1) }.map(\.id)
        s.mru = s.order
        if let f = focusedId, s.order.contains(f) { s.touch(f) }
        return s
    }

    private func correctFromFrames(_ name: String, _ ws: [Win], frames: [Int: CGRect], padding p: CGFloat) {
        guard ws.count >= 2, let layout = ws.first?.layout, layout.hasSuffix("accordion"),
              ws.allSatisfy({ $0.layout == layout && $0.rootLayout == layout }),  // flat tree
              ws.allSatisfy({ frames[$0.id] != nil }), var model = wss[name] else { return }
        let horizontal = layout.hasPrefix("h_")
        let spans = ws.map { w -> (Int, CGFloat, CGFloat) in
            let f = frames[w.id]!
            return horizontal ? (w.id, f.minX, f.maxX) : (w.id, f.minY, f.maxY)
        }
        // Only trust frames that were the same on the previous refresh (no animation in flight).
        let sig = spans.sorted { $0.0 < $1.0 }.map { "\($0.0):\(Int($0.1)):\(Int($0.2))" }.joined(separator: ",")
        defer { lastFrameSig[name] = sig }
        guard lastFrameSig[name] == sig else { return }

        let lo = spans.map(\.1).min()!, hi = spans.map(\.2).max()!
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= 3 }
        var first: Int?, last: Int?, beforeM: Int?, afterM: Int?
        for (id, a, b) in spans {
            let l = a - lo, r = hi - b
            if near(l, 0) && near(r, p) { first = id }
            else if near(l, p) && near(r, 0) { last = id }
            else if near(l, 0) && near(r, 2 * p) { beforeM = id }
            else if near(l, 2 * p) && near(r, 0) { afterM = id }
        }
        let before = model.order
        if let first { model.move(first, to: 0) }
        if let last { model.move(last, to: model.order.count) }
        // layoutAccordion pads around mostRecentInhabitedChild; that's our MRU top unless
        // the frames say otherwise (then the MRU is unknown and we leave it alone).
        if let m = model.mruTop, m != beforeM, m != afterM {
            if let b = beforeM, let mi = model.order.firstIndex(of: m), model.order.firstIndex(of: b) != mi - 1 {
                model.move(b, to: model.order.firstIndex(of: b)! < mi ? mi - 1 : mi)
            }
            if let a = afterM, let mi = model.order.firstIndex(of: m), model.order.firstIndex(of: a) != mi + 1 {
                model.move(a, to: model.order.firstIndex(of: a)! < mi ? mi : mi + 1)
            }
        }
        if model.order != before { wss[name] = model }
    }
}

// MARK: - UI

func roundedFont(_ size: CGFloat, _ weight: NSFont.Weight, mono: Bool = false) -> NSFont {
    let base = mono ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
    guard let d = base.fontDescriptor.withDesign(.rounded) else { return base }
    return NSFont(descriptor: d, size: size) ?? base
}

/// Spring-ish curve: fast start, slight overshoot, soft landing.
let springCurve = CAMediaTimingFunction(controlPoints: 0.25, 1.25, 0.35, 1.0)

final class ItemView: NSView {
    var onClick: (() -> Void)?
    private var area: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area!)
    }
    override func mouseEntered(with event: NSEvent) { glow(true) }
    override func mouseExited(with event: NSEvent) { glow(false) }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func glow(_ on: Bool) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.allowsImplicitAnimation = true
            layer?.backgroundColor = NSColor.white.withAlphaComponent(on ? 0.14 : 0).cgColor
        }
    }
}

final class Overlay {
    static let height: CGFloat = 32
    static let inset: CGFloat = 4

    let panel: NSPanel
    let root = NSView()
    let pill = NSGlassEffectView()       // the whole strip: clear, very see-through glass
    let bubble = NSGlassEffectView()     // slides under the focused window, melts with the pill
    let row = NSStackView()
    let host = NSView()
    let container = NSGlassEffectContainerView()
    var items: [Int: ItemView] = [:]
    var signature = ""
    var isShown = false

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: Self.height),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.alphaValue = 0
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        pill.style = .clear
        pill.tintColor = NSColor.black.withAlphaComponent(0.10)
        pill.cornerRadius = Self.height / 2
        pill.autoresizingMask = [.width, .height]

        bubble.style = .regular
        bubble.tintColor = NSColor.controlAccentColor.withAlphaComponent(0.55)

        row.orientation = .horizontal
        row.spacing = 2
        row.alignment = .centerY

        // Glass lives in the container; text sits in a plain view stacked on top of it.
        // (Views inside a glass container that aren't glass themselves aren't guaranteed to draw.)
        root.addSubview(pill)
        root.addSubview(bubble)
        container.spacing = 14  // close enough to merge: the bubble reads as liquid inside the pill
        container.contentView = root
        container.autoresizingMask = [.width, .height]

        host.wantsLayer = true
        host.addSubview(container)
        host.addSubview(row)
        panel.contentView = host
    }

    func show(_ wins: [Win], focused: Int?, onPick: @escaping (Int) -> Void) {
        guard !wins.isEmpty else { hide(); return }

        let sig = wins.map { "\($0.id)|\($0.app)|\($0.title)" }.joined(separator: "\n") + "#\(focused ?? -1)"
        let screen = targetScreen(wins)
        if sig != signature {
            signature = sig
            rebuild(wins, focused: focused, onPick: onPick)
        }

        row.layoutSubtreeIfNeeded()
        let content = row.fittingSize
        let size = NSSize(width: content.width + Self.inset * 2, height: Self.height)
        let vf = screen.visibleFrame  // below the menu bar, nudged right past the traffic lights
        let frame = NSRect(x: vf.minX + 78, y: vf.maxY - size.height - 6, width: size.width, height: size.height)

        let wasShown = isShown
        isShown = true
        if !wasShown || panel.screen != screen {
            panel.setFrame(frame, display: true)
        }
        layoutContents(size: size, focused: focused, animated: wasShown)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = wasShown ? 0.38 : 0.25
            ctx.timingFunction = wasShown ? springCurve : CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(frame, display: true)
            panel.animator().alphaValue = 1
        }
        panel.orderFrontRegardless()
    }

    private func hide() {
        guard isShown else { return }
        isShown = false
        signature = ""
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, !self.isShown else { return }
            self.panel.orderOut(nil)
        })
    }

    private func targetScreen(_ wins: [Win]) -> NSScreen {
        let screens = NSScreen.screens
        let idx = (wins.first?.screen ?? 1) - 1
        return screens.indices.contains(idx) ? screens[idx] : (NSScreen.main ?? screens[0])
    }

    private func rebuild(_ wins: [Win], focused: Int?, onPick: @escaping (Int) -> Void) {
        row.arrangedSubviews.forEach { $0.removeFromSuperview() }
        items = [:]
        let appCounts = Dictionary(grouping: wins, by: \.app).mapValues(\.count)

        for (i, w) in wins.enumerated() {
            let isFocused = w.id == focused
            var name = w.app
            if appCounts[w.app, default: 0] > 1, !w.title.isEmpty {
                let t = w.title.count > 22 ? String(w.title.prefix(21)) + "…" : w.title
                name += " · " + t
            }

            let num = NSTextField(labelWithString: "\(i + 1)")
            num.font = roundedFont(10, .bold, mono: true)
            num.textColor = isFocused ? NSColor.white.withAlphaComponent(0.75) : NSColor.labelColor.withAlphaComponent(0.4)

            let icon = NSImageView()
            icon.image = NSRunningApplication(processIdentifier: pid_t(w.pid))?.icon
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 16).isActive = true
            icon.alphaValue = isFocused ? 1 : 0.8

            let label = NSTextField(labelWithString: name)
            label.font = roundedFont(12.5, isFocused ? .semibold : .medium)
            label.textColor = isFocused ? .white : NSColor.labelColor.withAlphaComponent(0.78)
            label.lineBreakMode = .byTruncatingTail
            if isFocused {
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
                shadow.shadowBlurRadius = 2
                shadow.shadowOffset = NSSize(width: 0, height: -0.5)
                label.shadow = shadow
            }

            let inner = NSStackView(views: [num, icon, label])
            inner.orientation = .horizontal
            inner.spacing = 6
            inner.alignment = .centerY
            inner.setCustomSpacing(5, after: num)
            inner.translatesAutoresizingMaskIntoConstraints = false

            let item = ItemView()
            item.toolTip = "\(w.app) — \(w.title)"
            item.addSubview(inner)
            NSLayoutConstraint.activate([
                inner.leadingAnchor.constraint(equalTo: item.leadingAnchor, constant: 10),
                inner.trailingAnchor.constraint(equalTo: item.trailingAnchor, constant: -11),
                inner.centerYAnchor.constraint(equalTo: item.centerYAnchor),
                item.heightAnchor.constraint(equalToConstant: Self.height - Self.inset * 2),
            ])
            let id = w.id
            item.onClick = { onPick(id) }
            items[w.id] = item
            row.addArrangedSubview(item)
        }
    }

    private func layoutContents(size: NSSize, focused: Int?, animated: Bool) {
        host.frame = NSRect(origin: .zero, size: size)
        container.frame = host.bounds
        root.frame = host.bounds
        pill.frame = root.bounds
        pill.cornerRadius = size.height / 2
        row.frame = NSRect(x: Self.inset, y: Self.inset, width: size.width - Self.inset * 2, height: size.height - Self.inset * 2)
        row.layoutSubtreeIfNeeded()

        guard let f = focused, let item = items[f] else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                bubble.animator().alphaValue = 0
            }
            return
        }
        let target = item.convert(item.bounds, to: host)
        bubble.cornerRadius = target.height / 2
        let firstAppearance = bubble.alphaValue == 0
        if !animated || firstAppearance { bubble.frame = target }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.42
            ctx.timingFunction = springCurve
            ctx.allowsImplicitAnimation = true
            bubble.animator().frame = target
            bubble.animator().alphaValue = 1
        }
    }
}

// MARK: - Controller

final class Controller {
    let model = Model()
    let overlay = Overlay()
    let queue = DispatchQueue(label: "stackbar.aerospace")
    var shown: [Win] = []
    var lastWins: [Win] = []
    var bindings: [String: [String: [String]]] = [:]  // mode -> key -> commands
    var padding: CGFloat = 30
    var pending = false
    var buffer = Data()
    var optionHeld = false
    var optionSince: Date?

    func start() {
        model.load()
        padding = readPadding()
        DistributedNotificationCenter.default().addObserver(
            forName: commandNotification, object: nil, queue: .main
        ) { [weak self] n in self?.handle(command: n.object as? String ?? "") }
        startSubscription()
        // Catches closes and CLI-driven changes that emit no event; also settles frame checks.
        Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.scheduleRefresh() }
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.bindings = [:]
            self?.padding = self?.readPadding() ?? 30
        }
        // Polling the modifier state needs no Accessibility / Input Monitoring permission.
        if !pinned {
            Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.pollOption() }
        }
        scheduleRefresh()
    }

    func pollOption() {
        let down = NSEvent.modifierFlags.contains(.option)
        if down {
            let since = optionSince ?? Date()
            optionSince = since
            if !optionHeld && Date().timeIntervalSince(since) >= holdDelay {
                optionHeld = true
                render(lastWins)
                scheduleRefresh()
            }
        } else {
            optionSince = nil
            if optionHeld {
                optionHeld = false
                render(lastWins)
            }
        }
    }

    func readPadding() -> CGFloat {
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".aerospace.toml").path
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return 30 }
        for line in text.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("accordion-padding"), let v = t.split(separator: "=").last.flatMap({
                Double($0.split(separator: "#").first!.trimmingCharacters(in: .whitespaces)) }) {
                return CGFloat(v)
            }
        }
        return 30
    }

    func startSubscription() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: aerospacePath)
        p.arguments = ["subscribe", "--all"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { return }
            DispatchQueue.main.async { self?.ingest(d) }
        }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.startSubscription() }
        }
        try? p.run()
    }

    func ingest(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { handle(event: obj) }
        }
        scheduleRefresh()
        // A second pass once AeroSpace has laid the windows out, for the frame check.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.scheduleRefresh() }
    }

    func handle(event e: [String: Any]) {
        let ws = e["workspace"] as? String ?? ""
        switch e["_event"] as? String {
        case "focus-changed":
            model.focusChanged(e["windowId"] as? Int, ws)
        case "window-detected":
            if let id = e["windowId"] as? Int { model.windowDetected(id, ws) }
        case "binding-triggered":
            guard let mode = e["mode"] as? String, let key = e["binding"] as? String else { return }
            for cmd in commands(mode: mode, key: key) { apply(command: cmd) }
        default: break
        }
    }

    func commands(mode: String, key: String) -> [String] {
        if bindings[mode] == nil {
            let json = aerospace(["config", "--get", "mode.\(mode).binding", "--json"])
            var map: [String: [String]] = [:]
            if let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] {
                for (k, v) in obj { map[k] = (v as? [String]) ?? (v as? String).map { [$0] } ?? [] }
            }
            bindings[mode] = map
        }
        return bindings[mode]?[key] ?? []
    }

    func apply(command: String) {
        let t = command.split(separator: " ").map(String.init)
        guard t.first == "move", let dir = t.last, ["left", "right", "up", "down"].contains(dir) else { return }
        if t.contains("--window-id") { return }  // not the focused window; rare, let frames fix it
        var create = true
        if let i = t.firstIndex(of: "--boundaries-action"), t.indices.contains(i + 1) {
            create = t[i + 1] == "create-implicit-container"
        }
        guard let f = model.focusedId, let w = lastWins.first(where: { $0.id == f }), w.isTiled else { return }
        model.move(dir, createImplicitContainer: create, rootLayout: w.rootLayout)
    }

    func scheduleRefresh() {
        if pending { return }
        pending = true
        queue.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self else { return }
            let fmt = ["window-id", "app-name", "window-title", "window-layout", "workspace-root-container-layout",
                       "workspace", "workspace-is-focused", "monitor-appkit-nsscreen-screens-id", "app-pid"]
                .map { "%{\($0)}" }.joined(separator: "%{tab}")
            let list = aerospace(["list-windows", "--all", "--format", fmt])
            let focused = Int(aerospace(["list-windows", "--focused", "--format", "%{window-id}"])
                .trimmingCharacters(in: .whitespacesAndNewlines))
            var wins: [Win] = []
            for line in list.split(separator: "\n") {
                let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard f.count >= 9, let id = Int(f[0]) else { continue }
                wins.append(Win(id: id, app: f[1], title: f[2], layout: f[3], rootLayout: f[4],
                                workspace: f[5], wsFocused: f[6] == "true", screen: Int(f[7]) ?? 1,
                                pid: Int(f[8]) ?? 0))
            }
            let frames = Self.frames()
            DispatchQueue.main.async {
                self.pending = false
                guard !wins.isEmpty else { return }  // AeroSpace not reachable
                self.lastWins = wins
                if let focused, focused != self.model.focusedId,
                   let ws = wins.first(where: { $0.id == focused })?.workspace {
                    self.model.focusChanged(focused, ws)
                }
                self.model.reconcile(wins, frames: frames, padding: self.padding)
                self.model.save()
                self.render(wins)
            }
        }
    }

    static func frames() -> [Int: CGRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [:] }
        var out: [Int: CGRect] = [:]
        for w in list {
            guard let id = w[kCGWindowNumber as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b) else { continue }
            out[id] = r
        }
        return out
    }

    func render(_ wins: [Win]) {
        let focusedWs = wins.first(where: \.wsFocused)?.workspace
        let byId = Dictionary(uniqueKeysWithValues: wins.map { ($0.id, $0) })
        let ordered = focusedWs.flatMap { model.wss[$0] }?.order.compactMap { byId[$0] } ?? []
        shown = ordered
        let stacked = ordered.contains { $0.layout.hasSuffix("accordion") }
        let visible = ordered.count >= 2 && (showAlways || stacked) && (pinned || optionHeld)
        overlay.show(visible ? ordered : [], focused: model.focusedId) { [weak self] id in self?.focus(id) }
    }

    func focus(_ id: Int) {
        queue.async { [weak self] in
            aerospace(["focus", "--window-id", String(id)])
            DispatchQueue.main.async { self?.scheduleRefresh() }
        }
    }

    func handle(command: String) {
        let parts = command.split(separator: " ").map(String.init)
        guard let cmd = parts.first, !shown.isEmpty else { return }
        let cur = shown.firstIndex { $0.id == model.focusedId } ?? 0
        switch cmd {
        case "focus":
            if let n = parts.dropFirst().first.flatMap(Int.init), shown.indices.contains(n - 1) { focus(shown[n - 1].id) }
        case "next": focus(shown[(cur + 1) % shown.count].id)
        case "prev": focus(shown[(cur - 1 + shown.count) % shown.count].id)
        default: break
        }
    }
}

// MARK: - Main

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = Controller()
controller.start()
app.run()
