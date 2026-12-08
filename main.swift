import AppKit
import Carbon.HIToolbox
import SQLite3

enum Anim: String {
    case idle, runningRight, runningLeft, waving, jumping, failed, waiting, running, review, look

    var row: Int {
        switch self {
        case .idle: 0
        case .runningRight: 1
        case .runningLeft: 2
        case .waving: 3
        case .jumping: 4
        case .failed: 5
        case .waiting: 6
        case .running: 7
        case .review: 8
        case .look: 9
        }
    }

    var frames: Int {
        switch self {
        case .idle, .waiting, .running, .review: 6
        case .runningRight, .runningLeft, .failed, .look: 8
        case .waving: 4
        case .jumping: 5
        }
    }

    var fps: Double {
        let seconds: Double = switch self {
        case .idle: 1.1
        case .runningRight, .runningLeft: 1.06
        case .waving: 0.7
        case .jumping: 0.84
        case .failed: 1.22
        case .waiting: 1.01
        case .running: 0.82
        case .review: 1.03
        case .look: 1.0
        }
        return Double(frames) / seconds
    }
}

enum AgentState: Equatable {
    case idle
    case running(String)
    case waiting(String)
    case review(String)
    case failed(String)
}

final class T3State {
    private let dbPath: String
    private var db: OpaquePointer?

    init() {
        let home = ProcessInfo.processInfo.environment["T3CODE_HOME"] ?? (NSHomeDirectory() + "/.t3")
        dbPath = home + "/userdata/statev2.sqlite"
    }

    deinit { sqlite3_close(db) }

    private func open() -> Bool {
        if db != nil { return true }
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            db = nil
            return false
        }
        sqlite3_busy_timeout(db, 200)
        return true
    }

    private func firstRow(_ sql: String) -> [String]? {
        guard open() else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_close(db)
            db = nil
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return (0..<sqlite3_column_count(stmt)).map { i in
            sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
        }
    }

    private static let live = "t.deleted_at IS NULL AND t.archived_at IS NULL"

    func read(ackedAt: String) -> AgentState {
        if let r = firstRow("""
            SELECT t.title, (SELECT COUNT(DISTINCT q.thread_id) FROM orchestration_v2_projection_runtime_requests q WHERE q.status = 'pending')
            FROM orchestration_v2_projection_runtime_requests rq
            JOIN orchestration_v2_projection_threads t USING (thread_id)
            WHERE rq.status = 'pending' AND \(Self.live)
            ORDER BY rq.created_at DESC LIMIT 1
            """) ?? firstRow("""
            SELECT t.title, 1 FROM orchestration_v2_projection_runs r
            JOIN orchestration_v2_projection_threads t USING (thread_id)
            WHERE r.status = 'waiting' AND \(Self.live)
            ORDER BY r.requested_at DESC LIMIT 1
            """) {
            return .waiting(label(r[0], count: Int(r[1]) ?? 1, verb: "needs you"))
        }
        if let r = firstRow("""
            SELECT t.title, (SELECT COUNT(DISTINCT x.thread_id) FROM orchestration_v2_projection_runs x
                             JOIN orchestration_v2_projection_threads tt USING (thread_id)
                             WHERE x.status IN ('queued','preparing','starting','running')
                               AND tt.deleted_at IS NULL AND tt.archived_at IS NULL)
            FROM orchestration_v2_projection_runs r
            JOIN orchestration_v2_projection_threads t USING (thread_id)
            WHERE r.status IN ('queued','preparing','starting','running') AND \(Self.live)
            ORDER BY r.requested_at DESC LIMIT 1
            """) {
            return .running(label(r[0], count: Int(r[1]) ?? 1, verb: "working"))
        }
        if let r = firstRow("""
            SELECT t.title, r.status, r.completed_at FROM orchestration_v2_projection_runs r
            JOIN orchestration_v2_projection_threads t USING (thread_id)
            WHERE r.status IN ('completed','failed') AND \(Self.live)
              AND r.completed_at > '\(ackedAt)'
              AND r.completed_at > strftime('%Y-%m-%dT%H:%M:%fZ', 'now', '-45 seconds')
            ORDER BY r.completed_at DESC LIMIT 1
            """) {
            return r[1] == "failed" ? .failed("Failed: \(r[0])") : .review("Done: \(r[0])")
        }
        return .idle
    }

    func rows(_ sql: String) -> [[String]] {
        guard open() else { return [] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [[String]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((0..<sqlite3_column_count(stmt)).map { i in
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            })
        }
        return out
    }

    private func label(_ title: String, count: Int, verb: String) -> String {
        count > 1 ? "\(title) + \(count - 1) more \(verb)" : "\(title) \(verb)"
    }
}

final class PetView: NSView {
    var image: CGImage?
    var onMouseDown: ((NSEvent) -> Void)?
    var onMouseDragged: ((NSEvent) -> Void)?
    var onMouseUp: ((NSEvent) -> Void)?
    var onHover: ((Bool) -> Void)?
    var badgeCount = 0
    var ringStarted: Date?

    var bellRect: NSRect {
        let side = (bounds.width * 0.26).rounded()
        return NSRect(x: bounds.width - side - 2, y: 2, width: side, height: side)
    }

    private static let bellImage: NSImage? = {
        let cfg = NSImage.SymbolConfiguration(pointSize: 64, weight: .semibold)
            .applying(.init(paletteColors: [NSColor(calibratedRed: 0.98, green: 0.74, blue: 0.16, alpha: 1)]))
        return NSImage(systemSymbolName: "bell.fill", accessibilityDescription: "Notifications")?
            .withSymbolConfiguration(cfg)
    }()

    private func drawBell() {
        guard badgeCount > 0, let bell = Self.bellImage else { return }
        let r = bellRect
        var angle: CGFloat = 0
        if let start = ringStarted {
            let t = Date().timeIntervalSince(start)
            if t < 1.4 { angle = sin(t * 28) * 0.45 * (1 - t / 1.4) } else { ringStarted = nil }
        }
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.saveGState()
        ctx.translateBy(x: r.midX, y: r.minY + r.height * 0.12)
        ctx.rotate(by: angle)
        ctx.translateBy(x: -r.midX, y: -(r.minY + r.height * 0.12))

        let disc = NSBezierPath(ovalIn: r)
        NSColor(white: 0.12, alpha: 0.92).setFill()
        disc.fill()
        NSColor(white: 1, alpha: 0.18).setStroke()
        disc.lineWidth = 1
        disc.stroke()
        let inset = r.insetBy(dx: r.width * 0.22, dy: r.height * 0.22)
        let ar = bell.size.width / bell.size.height
        let iw = min(inset.width, inset.height * ar), ih = iw / ar
        bell.draw(in: NSRect(x: inset.midX - iw / 2, y: inset.midY - ih / 2, width: iw, height: ih),
                  from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        ctx.restoreGState()

        let text = badgeCount > 99 ? "99+" : "\(badgeCount)"
        let font = NSFont.systemFont(ofSize: max(8, r.height * 0.36), weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let ts = (text as NSString).size(withAttributes: attrs)
        let bh = ts.height + 1
        let bw = max(bh, ts.width + bh * 0.5)
        let badge = NSRect(x: r.maxX - bw * 0.75, y: r.minY - bh * 0.25, width: bw, height: bh)
        let pill = NSBezierPath(roundedRect: badge, xRadius: bh / 2, yRadius: bh / 2)
        NSColor.systemRed.setFill()
        pill.fill()
        NSColor(white: 0.12, alpha: 1).setStroke()
        pill.lineWidth = 1.5
        pill.stroke()
        (text as NSString).draw(at: NSPoint(x: badge.midX - ts.width / 2, y: badge.midY - ts.height / 2), withAttributes: attrs)
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let image, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.interpolationQuality = .high
        ctx.saveGState()
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: bounds)
        ctx.restoreGState()
        drawBell()
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self))
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
    override func mouseDown(with event: NSEvent) { onMouseDown?(event) }
    override func mouseDragged(with event: NSEvent) { onMouseDragged?(event) }
    override func mouseUp(with event: NSEvent) { onMouseUp?(event) }
}

final class Pet: NSObject, NSApplicationDelegate {
    private let cellW = 192, cellH = 208
    private var frames: [[CGImage]] = []
    private var panel: NSPanel!
    private let view = PetView()
    private let state = T3State()
    private let mini = MiniPanel()
    private lazy var bar = BarPanel(model: mini.model)
    private var barHoverUntil = Date.distantPast
    private var hotKey: EventHotKeyRef?
    private let defaults = UserDefaults.standard

    private var agent: AgentState = .idle
    private var oneShot: Anim?
    private var anim: Anim = .idle
    private var frame = 0
    private var lastTick = Date()
    private var hovering = false
    private var dragOrigin: NSPoint?
    private var dragMoved = false
    private var dragDir: Anim?
    private var lastDragAt = Date.distantPast
    private var lastAttention = 0
    private var ackedAt = ISO8601DateFormatter.withMillis.string(from: Date())

    private var scale: CGFloat {
        get { CGFloat(defaults.object(forKey: "scale") as? Double ?? 0.55) }
        set { defaults.set(Double(newValue), forKey: "scale") }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        loadSprites()
        let size = NSSize(width: CGFloat(cellW) * scale, height: CGFloat(cellH) * scale)
        let screen = NSScreen.main?.visibleFrame ?? .zero
        let origin = NSPoint(
            x: defaults.object(forKey: "x") as? Double ?? Double(screen.maxX - size.width - 24),
            y: defaults.object(forKey: "y") as? Double ?? Double(screen.minY + 24)
        )
        panel = NSPanel(contentRect: NSRect(origin: origin, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        view.frame = NSRect(origin: .zero, size: size)
        view.autoresizingMask = [.width, .height]
        panel.contentView = view
        panel.orderFrontRegardless()
        if !NSScreen.screens.contains(where: { $0.frame.intersects(panel.frame) }) {
            panel.setFrameOrigin(NSPoint(x: screen.maxX - size.width - 24, y: screen.minY + 24))
        }

        view.onHover = { [weak self] inside in
            guard let self else { return }
            self.hovering = inside
            if inside, self.dragOrigin == nil { self.play(.waving) }
        }
        view.onMouseDown = { [weak self] e in self?.mouseDown(e) }
        view.onMouseDragged = { [weak self] e in self?.mouseDragged(e) }
        view.onMouseUp = { [weak self] e in self?.mouseUp(e) }
        view.menu = buildMenu()
        mini.anchor = panel
        bar.anchor = panel
        bar.reposition()
        mini.model.onSent = { [weak self] in self?.play(.jumping) }
        registerHotKey()

        play(.waving)
        poll()
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.poll() }
        Timer.scheduledTimer(withTimeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func loadSprites() {
        let path = Bundle.main.path(forResource: "spritesheet", ofType: "png")
            ?? (NSHomeDirectory() + "/.t3-pet/spritesheet.png")
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let sheet = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            fatalError("Missing sprite sheet at \(path)")
        }
        frames = (0..<(sheet.height / cellH)).map { row in
            (0..<(sheet.width / cellW)).compactMap { col in
                sheet.cropping(to: CGRect(x: col * cellW, y: row * cellH, width: cellW, height: cellH))
            }
        }
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "New Thread…", action: #selector(newThread), keyEquivalent: "").target = self
        menu.addItem(withTitle: "New Thread by Voice  ⌃⇧Space", action: #selector(voiceThread), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Open T3 Code", action: #selector(openT3), keyEquivalent: "").target = self
        menu.addItem(.separator())
        for (title, s) in [("Small", 0.4), ("Medium", 0.55), ("Large", 0.75)] {
            let item = menu.addItem(withTitle: title, action: #selector(resize(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = s
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit T3 Pet", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        return menu
    }

    @objc private func resize(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? Double else { return }
        scale = CGFloat(s)
        var f = panel.frame
        let newSize = NSSize(width: CGFloat(cellW) * scale, height: CGFloat(cellH) * scale)
        f.origin.x += (f.width - newSize.width) / 2
        f.size = newSize
        panel.setFrame(f, display: true)
        bar.reposition()
        savePosition()
    }

    @objc private func newThread() {
        mini.model.composing = true
    }

    @objc func voiceThread() {
        if mini.model.dictating == nil { play(.waving) }
        mini.model.voiceThread()
    }

    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, ctx in
            guard let ctx else { return noErr }
            let pet = Unmanaged<Pet>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async { pet.voiceThread() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | shiftKey),
                            EventHotKeyID(signature: OSType(0x5433_5054), id: 1),
                            GetApplicationEventTarget(), 0, &hotKey)
    }

    @objc private func openT3() {
        ackedAt = ISO8601DateFormatter.withMillis.string(from: Date())
        if case .review = agent { agent = .idle }
        if case .failed = agent { agent = .idle }
        let ws = NSWorkspace.shared
        if let url = ws.urlForApplication(withBundleIdentifier: "com.t3tools.t3code")
            ?? ["/Applications/T3 Code (Beta).app", "/Applications/T3 Code.app"]
                .map(URL.init(fileURLWithPath:))
                .first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            ws.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private func mouseDown(_ e: NSEvent) {
        dragOrigin = NSEvent.mouseLocation
        dragMoved = false
    }

    private func mouseDragged(_ e: NSEvent) {
        guard let start = dragOrigin else { return }
        let now = NSEvent.mouseLocation
        let dx = now.x - start.x, dy = now.y - start.y
        if !dragMoved, abs(dx) + abs(dy) < 3 { return }
        dragMoved = true
        var o = panel.frame.origin
        o.x += dx
        o.y += dy
        panel.setFrameOrigin(o)
        if mini.isShown { mini.reposition() }
        bar.reposition()
        dragOrigin = now
        if abs(dx) > 0.5 { dragDir = dx > 0 ? .runningRight : .runningLeft }
        lastDragAt = Date()
    }

    private func mouseUp(_ e: NSEvent) {
        if dragMoved {
            savePosition()
            play(.jumping)
        } else {
            mini.toggle()
        }
        dragOrigin = nil
        dragMoved = false
        dragDir = nil
    }

    private func savePosition() {
        defaults.set(Double(panel.frame.origin.x), forKey: "x")
        defaults.set(Double(panel.frame.origin.y), forKey: "y")
    }

    private func poll() {
        let items = state.activity()
        if items != mini.model.activity { mini.model.activity = items }
        let count = mini.model.attentionCount
        if count != lastAttention || view.badgeCount != count {
            if count > lastAttention { view.ringStarted = Date() }
            lastAttention = count
            view.badgeCount = count
            view.needsDisplay = true
        }
        view.toolTip = tooltip
        let next = state.read(ackedAt: ackedAt)
        guard next != agent else { return }
        let prev = agent
        agent = next
        switch next {
        case .review: if case .running = prev { play(.jumping) }
        case .waiting: if case .waiting = prev {} else { play(.waving) }
        default: break
        }
        view.toolTip = tooltip
    }

    private var tooltip: String {
        let status = switch agent {
        case .idle: "T3 Code is idle"
        case .running(let s), .waiting(let s), .review(let s), .failed(let s): s
        }
        let attention = mini.model.visible.filter(\.needsAttention)
        guard !attention.isEmpty else { return status + "\nClick for T3 Mini" }
        let lines = attention.prefix(12).map { "• \($0.title) — \(StatusStyle($0.kind).label)" }
        let more = attention.count > 12 ? ["…and \(attention.count - 12) more"] : []
        return ([status, "", "Needs your attention (\(attention.count)):"] + lines + more).joined(separator: "\n")
    }

    private func play(_ a: Anim) {
        oneShot = a
        setAnim(a)
    }

    private func setAnim(_ a: Anim) {
        guard a != anim else { return }
        anim = a
        frame = 0
        lastTick = .distantPast
    }

    private var baseAnim: Anim {
        if mini.model.dictating != nil { return .waiting }
        return switch agent {
        case .idle: .idle
        case .running: .running
        case .waiting: .waiting
        case .review: .review
        case .failed: .failed
        }
    }

    private func lookFrame() -> CGImage? {
        guard case .idle = agent, oneShot == nil, frames.count > 10, mini.model.dictating == nil else { return nil }
        let m = NSEvent.mouseLocation
        let f = panel.frame
        let c = NSPoint(x: f.midX, y: f.minY + f.height * 0.72)
        let dx = m.x - c.x, dy = m.y - c.y
        let dist = hypot(dx, dy)
        guard dist > f.width * 0.35, dist < 420 else { return nil }
        let deg = (atan2(dx, dy) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
        let idx = Int((deg / 22.5).rounded()) % 16
        return frames[9 + idx / 8][idx % 8]
    }

    private func updateBarHover() {
        let m = NSEvent.mouseLocation
        let over = panel.frame.insetBy(dx: -4, dy: -4).contains(m) || (bar.panel.isVisible && bar.frame.contains(m))
        if over { barHoverUntil = Date().addingTimeInterval(0.35) }
        let expanded = Date() < barHoverUntil && dragOrigin == nil
        if mini.model.barExpanded != expanded { mini.model.barExpanded = expanded }
    }

    private func tick() {
        updateBarHover()
        if dragOrigin != nil, dragMoved {
            if Date().timeIntervalSince(lastDragAt) > 0.25 { dragDir = nil }
            oneShot = nil
            setAnim(dragDir ?? .jumping)
        } else if oneShot == nil {
            if let look = lookFrame() {
                if view.image !== look { view.image = look; view.needsDisplay = true }
                anim = .look
                return
            }
            setAnim(hovering && agent == .idle ? .jumping : baseAnim)
        }

        if view.ringStarted != nil { view.needsDisplay = true }
        let now = Date()
        guard now.timeIntervalSince(lastTick) >= 1.0 / anim.fps else { return }
        lastTick = now
        let row = frames[anim.row]
        view.image = row[min(frame, anim.frames - 1, row.count - 1)]
        view.needsDisplay = true
        frame += 1
        if frame >= anim.frames {
            frame = 0
            if let o = oneShot, o == anim { oneShot = nil }
        }
    }
}

extension ISO8601DateFormatter {
    static let withMillis: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

signal(SIGPIPE, SIG_IGN)
let app = NSApplication.shared
let delegate = Pet()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
