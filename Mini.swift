import AppKit
import Combine
import SwiftUI

enum Shell {
    static let t3 = NSHomeDirectory() + "/.t3/bin/t3"
    static let hexCandidates = ["/Applications/Hex.app/Contents/MacOS/hex", NSHomeDirectory() + "/Applications/Hex.app/Contents/MacOS/hex"]
    static var hex: String? { hexCandidates.first { FileManager.default.isExecutableFile(atPath: $0) } }

    @discardableResult
    static func run(_ exe: String, _ args: [String], stdin: String? = nil,
                    done: @escaping (Int32, String, String) -> Void = { _, _, _ in }) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let inPipe = stdin.map { _ in Pipe() }
        p.standardInput = inPipe ?? FileHandle.nullDevice
        DispatchQueue.global().async {
            do { try p.run() } catch {
                DispatchQueue.main.async { done(-1, "", error.localizedDescription) }
                return
            }
            if let inPipe, let stdin {
                DispatchQueue.global().async {
                    try? inPipe.fileHandleForWriting.write(contentsOf: Data(stdin.utf8))
                    try? inPipe.fileHandleForWriting.close()
                }
            }
            let o = out.fileHandleForReading.readDataToEndOfFile()
            let e = err.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let so = String(decoding: o, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let se = String(decoding: e, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async { done(p.terminationStatus, so, se) }
        }
        return p
    }
}

enum T3Links {
    static var environmentId: String {
        let home = ProcessInfo.processInfo.environment["T3CODE_HOME"] ?? (NSHomeDirectory() + "/.t3")
        return (try? String(contentsOfFile: home + "/userdata/environment-id", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func openThread(_ id: String) {
        let enc = { (s: String) in s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? s }
        if let url = URL(string: "t3code://threads/\(enc(environmentId))/\(enc(id))") {
            NSWorkspace.shared.open(url)
        }
    }
}

final class MiniModel: ObservableObject {
    enum DictationTarget: Equatable { case composer, reply(String) }

    @Published var activity: [ActivityItem] = []
    @Published var projects: [ProjectRef] = []
    @Published var projectId: String = UserDefaults.standard.string(forKey: "projectId") ?? "" {
        didSet { UserDefaults.standard.set(projectId, forKey: "projectId") }
    }
    @Published var draft = ""
    @Published var replyTo: String?
    @Published var replyDraft = ""
    @Published var dictating: DictationTarget?
    @Published var transcribing = false
    @Published var sending = false
    @Published var composing = false
    @Published var barExpanded = false
    @Published var toast: (text: String, threadId: String?)?
    @Published var showActivity = UserDefaults.standard.object(forKey: "showActivity") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showActivity, forKey: "showActivity") }
    }
    @Published private(set) var dismissed: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "dismissed") ?? [])

    var onSent: (() -> Void)?
    var onClose: (() -> Void)?
    var autoSendAfterDictation = false
    private var dictationProcess: Process?

    var visible: [ActivityItem] { activity.filter { !dismissed.contains($0.dismissKey) } }
    var attentionCount: Int { visible.filter(\.needsAttention).count }
    var hexAvailable: Bool { Shell.hex != nil }
    var project: ProjectRef? { projects.first { $0.id == projectId } ?? projects.first }

    func dismiss(_ item: ActivityItem) {
        dismissed.insert(item.dismissKey)
        let live = Set(activity.map(\.dismissKey))
        UserDefaults.standard.set(Array(dismissed.intersection(live)), forKey: "dismissed")
    }

    func dismissAllDone() {
        visible.filter { $0.kind == .done || $0.kind == .failed }.forEach(dismiss)
    }

    func open(_ item: ActivityItem) {
        T3Links.openThread(item.id)
        if item.kind == .done || item.kind == .failed { dismiss(item) }
    }

    func startThread(_ spoken: String? = nil) {
        let text = (spoken ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let keepSpoken = {
            guard spoken != nil else { return }
            self.draft = self.draft.isEmpty ? text : self.draft + "\n" + text
            self.composing = true
        }
        guard !sending else { return keepSpoken() }
        if projects.isEmpty { projects = T3State().projects() }
        guard let project else {
            keepSpoken()
            toast = ("No T3 project to start the thread in", nil)
            clearToastLater()
            return
        }
        sending = true
        let submitted = spoken == nil ? draft : ""
        Shell.run(Shell.t3, ["thread", "start", project.id, "-", "--generate-title"], stdin: text) { [weak self] code, out, err in
            guard let self else { return }
            self.sending = false
            if code == 0 {
                if spoken == nil, self.draft.hasPrefix(submitted) {
                    self.draft = String(self.draft.dropFirst(submitted.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                self.composing = !self.draft.isEmpty && (spoken == nil || self.composing)
                let id = out.split(separator: "\n").last.map(String.init)
                self.toast = ("Started in \(project.title)", id)
                self.onSent?()
            } else {
                keepSpoken()
                self.toast = ("Couldn't start: \(err.isEmpty ? out : err)", nil)
            }
            self.clearToastLater()
        }
    }

    func sendReply(to item: ActivityItem) {
        let text = replyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sending else { return }
        sending = true
        Shell.run(Shell.t3, ["thread", "send", item.id, "-"], stdin: text) { [weak self] code, out, err in
            guard let self else { return }
            self.sending = false
            if code == 0 {
                self.replyDraft = ""
                self.replyTo = nil
                self.dismiss(item)
                self.toast = ("Sent to \(item.title)", item.id)
                self.onSent?()
            } else {
                self.toast = ("Couldn't send: \(err.isEmpty ? out : err)", nil)
            }
            self.clearToastLater()
        }
    }

    func toggleDictation(_ target: DictationTarget) {
        guard let hex = Shell.hex else {
            toast = ("Hex isn't installed", nil)
            clearToastLater()
            return
        }
        if dictating != nil {
            transcribing = true
            Shell.run(hex, ["dictation", "stop"])
            return
        }
        dictating = target
        dictationProcess = Shell.run(hex, ["dictation", "start", "--print"]) { [weak self] code, out, err in
            guard let self else { return }
            let target = self.dictating
            self.dictating = nil
            self.transcribing = false
            self.dictationProcess = nil
            let autoSend = self.autoSendAfterDictation
            self.autoSendAfterDictation = false
            switch code {
            case 0 where !out.isEmpty:
                switch target {
                case .composer:
                    if autoSend {
                        self.startThread(out)
                    } else {
                        self.draft = self.draft.isEmpty ? out : self.draft + " " + out
                    }
                case .reply(let id):
                    let sameRow = self.replyTo == id
                    self.replyTo = id
                    self.replyDraft = !sameRow || self.replyDraft.isEmpty ? out : self.replyDraft + " " + out
                case nil: break
                }
            case 0, 4:
                self.toast = ("Didn't catch that", nil)
                self.clearToastLater()
            case 3:
                self.toast = ("Hex isn't running", nil)
                self.clearToastLater()
                Shell.run(hex, ["start"])
            default:
                self.toast = ("Dictation failed: \(err.isEmpty ? "exit \(code)" : err)", nil)
                self.clearToastLater()
            }
        }
    }

    func voiceThread() {
        if dictating == .composer {
            toggleDictation(.composer)
            return
        }
        guard dictating == nil else { return }
        autoSendAfterDictation = true
        toggleDictation(.composer)
    }

    func cancelDictation() {
        guard dictating != nil, let hex = Shell.hex else { return }
        autoSendAfterDictation = false
        Shell.run(hex, ["dictation", "cancel"])
    }

    private func clearToastLater() {
        let current = toast?.text
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            if self?.toast?.text == current { self?.toast = nil }
        }
    }
}

struct StatusStyle {
    let label: String
    let color: Color

    init(_ kind: ActivityItem.Kind) {
        switch kind {
        case .input: (label, color) = ("Needs input", .indigo)
        case .approval: (label, color) = ("Needs approval", .orange)
        case .failed: (label, color) = ("Blocked", .red)
        case .done: (label, color) = ("Ready", .green)
        case .running: (label, color) = ("Running", .blue)
        case .background: (label, color) = ("Waiting", .teal)
        }
    }
}

struct MicButton: View {
    @ObservedObject var model: MiniModel
    let target: MiniModel.DictationTarget

    var body: some View {
        let active = model.dictating == target
        Button { model.toggleDictation(target) } label: {
            Image(systemName: active ? (model.transcribing ? "waveform" : "stop.circle.fill") : "mic.fill")
                .symbolEffect(.pulse, isActive: active)
                .foregroundStyle(active ? Color.red : Color.secondary)
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .disabled(!model.hexAvailable || (model.dictating != nil && !active))
        .help(model.hexAvailable ? (active ? "Stop dictating" : "Dictate with Hex") : "Install Hex to dictate")
    }
}

struct ActivityRow: View {
    @ObservedObject var model: MiniModel
    let item: ActivityItem
    @State private var hovering = false
    @FocusState private var replyFocused: Bool

    var body: some View {
        let style = StatusStyle(item.kind)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Circle().fill(style.color).frame(width: 8, height: 8).padding(.top, 5)
                    .opacity(item.kind == .running ? (hovering ? 1 : 0.85) : 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                    HStack(spacing: 4) {
                        Text(style.label).foregroundStyle(style.color)
                        if !item.project.isEmpty { Text("•"); Text(item.project) }
                    }
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    if !item.snippet.isEmpty {
                        Text(item.snippet).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 4)
                HStack(spacing: 2) {
                    iconButton("arrowshape.turn.up.left", "Reply") {
                        model.replyTo = model.replyTo == item.id ? nil : item.id
                        model.replyDraft = ""
                    }
                    iconButton("arrow.up.forward.app", "Open in T3 Code") { model.open(item) }
                    if item.needsAttention {
                        iconButton("xmark", "Dismiss") { model.dismiss(item) }
                    }
                }
                .opacity(hovering || model.replyTo == item.id ? 1 : 0)
            }
            if model.replyTo == item.id {
                HStack(spacing: 6) {
                    TextField("Follow up", text: $model.replyDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .focused($replyFocused)
                        .onSubmit { model.sendReply(to: item) }
                        .onExitCommand { model.replyTo = nil }
                    MicButton(model: model, target: .reply(item.id))
                    Button { model.sendReply(to: item) } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 18))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(model.replyDraft.isEmpty ? Color.secondary : Color.accentColor)
                    .disabled(model.replyDraft.isEmpty || model.sending)
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
                .padding(.leading, 16)
                .onAppear { replyFocused = true }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(hovering ? 0.06 : 0)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { model.open(item) }
    }

    private func iconButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(.secondary).help(help)
    }
}

struct MiniView: View {
    @ObservedObject var model: MiniModel
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if model.visible.isEmpty {
                Text("Nothing running. Hover me to start a thread.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.bottom, 2)
            } else if model.showActivity {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(model.visible) { ActivityRow(model: model, item: $0) }
                    }
                }
                .frame(maxHeight: 330)
                .fixedSize(horizontal: false, vertical: true)
            }
            if let toast = model.toast {
                HStack(spacing: 6) {
                    Text(toast.text).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                    if let id = toast.threadId {
                        Button("Open") { T3Links.openThread(id) }.buttonStyle(.link).font(.system(size: 11))
                    }
                }
                .padding(.horizontal, 6)
            }
        }
        .padding(10)
        .frame(width: 360)
        .background(VisualEffect().clipShape(RoundedRectangle(cornerRadius: 16)))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.primary.opacity(0.12)))
        .onExitCommand { model.onClose?() }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text("T3 Code").font(.system(size: 12, weight: .semibold))
            if model.attentionCount > 0 {
                Text("\(model.attentionCount)").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 1).background(Capsule().fill(Color.red))
            }
            Spacer()
            if model.visible.contains(where: { $0.kind == .done || $0.kind == .failed }) && model.showActivity {
                Button("Clear ready") { model.dismissAllDone() }.buttonStyle(.plain)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Button { model.showActivity.toggle() } label: {
                Image(systemName: model.showActivity ? "chevron.down" : "chevron.up")
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .help(model.showActivity ? "Hide activity" : "Show activity")
            Button { model.onClose?() } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Close")
        }
        .font(.system(size: 11, weight: .semibold))
        .padding(.horizontal, 6)
    }
}

struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }

    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class MiniPanel {
    let model = MiniModel()
    private let panel: KeyPanel
    private let host: NSHostingView<MiniView>
    private var bag = Set<AnyCancellable>()
    weak var anchor: NSWindow?
    var isShown: Bool { panel.isVisible }

    init() {
        host = NSHostingView(rootView: MiniView(model: model))
        panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 200),
                         styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                         backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = host
        model.onClose = { [weak self] in self?.hide() }
        model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.reposition() } }
            .store(in: &bag)
    }

    func toggle() { isShown ? hide() : show() }

    func show() {
        model.projects = T3State().projects()
        reposition()
        panel.makeKeyAndOrderFront(nil)
    }

    func hide() {
        model.replyTo = nil
        model.cancelDictation()
        panel.orderOut(nil)
    }

    func reposition() {
        guard let anchor else { return }
        let size = host.fittingSize
        let a = anchor.frame
        let screen = (anchor.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        var x = a.midX - size.width / 2
        var y = a.maxY + 6
        if y + size.height > screen.maxY { y = a.minY - size.height - 6 }
        if y < screen.minY { y = max(screen.minY, a.midY - size.height / 2); x = a.minX - size.width - 8 }
        if x < screen.minX { x = a.maxX + 8 }
        x = min(max(x, screen.minX + 4), screen.maxX - size.width - 4)
        y = min(max(y, screen.minY + 4), screen.maxY - size.height - 4)
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }
}

struct BarView: View {
    @ObservedObject var model: MiniModel
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if model.composing {
                composer
            } else if model.dictating == .composer {
                listening
            } else if model.sending {
                capsule { HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Starting thread…").font(.system(size: 12)) }.padding(.horizontal, 14) }
            } else if let toast = model.toast {
                capsule {
                    HStack(spacing: 8) {
                        Text(toast.text).font(.system(size: 12)).lineLimit(1)
                        if let id = toast.threadId {
                            Button("Open") { T3Links.openThread(id); model.toast = nil }
                                .buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.accentColor)
                        }
                    }
                    .padding(.horizontal, 14)
                }
            } else if model.barExpanded {
                capsule {
                    HStack(spacing: 0) {
                        barButton("square.and.pencil", "New thread") { model.composing = true }
                        Divider().frame(height: 16)
                        barButton("waveform", model.hexAvailable ? "New thread by voice (Hex)" : "Install Hex for voice") { model.voiceThread() }
                            .disabled(!model.hexAvailable)
                    }
                    .padding(.horizontal, 4)
                }
            } else {
                Capsule().fill(Color.gray.opacity(0.55)).frame(width: 34, height: 6).padding(.vertical, 13).padding(.horizontal, 30)
            }
        }
        .padding(10)
        .fixedSize()
        .animation(.spring(duration: 0.25), value: model.barExpanded)
        .animation(.spring(duration: 0.25), value: model.composing)
    }

    private func capsule<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        content()
            .frame(height: 32)
            .background(Capsule().fill(.regularMaterial))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12)))
            .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
    }

    private func barButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium)).frame(width: 38, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(.primary.opacity(0.8)).help(help)
    }

    private var listening: some View {
        capsule {
            HStack(spacing: 10) {
                Image(systemName: "waveform").foregroundStyle(.red).symbolEffect(.variableColor.iterative, isActive: !model.transcribing)
                Text(model.transcribing ? "Transcribing…" : "Listening…").font(.system(size: 12))
                Button { model.voiceThread() } label: { Image(systemName: "stop.circle.fill").font(.system(size: 17)) }
                    .buttonStyle(.plain).foregroundStyle(.red).help("Stop and start the thread")
                Button { model.cancelDictation() } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Cancel")
            }
            .padding(.horizontal, 14)
        }
    }

    private var composer: some View {
        HStack(spacing: 8) {
            Menu {
                Section("Project") {
                    ForEach(model.projects) { p in
                        Button { model.projectId = p.id } label: {
                            if p.id == model.project?.id { Label(p.title, systemImage: "checkmark") } else { Text(p.title) }
                        }
                    }
                }
            } label: {
                Image(systemName: "plus").font(.system(size: 14, weight: .medium))
                    .frame(width: 30, height: 30).background(Circle().fill(Color.primary.opacity(0.08)))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Project: \(model.project?.title ?? "none")")
            TextField(model.dictating == .composer ? "Listening…" : "Ask T3 in \(model.project?.title ?? "a project")", text: $model.draft)
                .textFieldStyle(.plain).font(.system(size: 14))
                .focused($focused)
                .onSubmit { model.startThread() }
                .onExitCommand { model.composing = false }
            MicButton(model: model, target: .composer)
            Button { model.startThread() } label: {
                Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(model.draft.isEmpty ? Color.gray.opacity(0.5) : Color.accentColor))
            }
            .buttonStyle(.plain).disabled(model.draft.isEmpty || model.sending)
        }
        .padding(.horizontal, 6)
        .frame(width: 360, height: 42)
        .background(Capsule().fill(.regularMaterial))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        .onAppear { DispatchQueue.main.async { focused = true } }
    }
}

final class BarPanel {
    let panel: KeyPanel
    private let host: NSHostingView<BarView>
    private let model: MiniModel
    private var bag = Set<AnyCancellable>()
    weak var anchor: NSWindow?

    init(model: MiniModel) {
        self.model = model
        host = NSHostingView(rootView: BarView(model: model))
        panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50),
                         styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                         backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = host
        model.$composing.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] composing in
            guard let self else { return }
            if composing {
                self.model.projects = T3State().projects()
                DispatchQueue.main.async { self.reposition(); self.panel.makeKeyAndOrderFront(nil) }
            } else if self.panel.isKeyWindow {
                self.panel.orderOut(nil)
                DispatchQueue.main.async { self.reposition(); self.panel.orderFrontRegardless() }
            }
        }.store(in: &bag)
        model.objectWillChange.receive(on: RunLoop.main)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.reposition() } }
            .store(in: &bag)
    }

    var frame: NSRect { panel.frame }

    func reposition() {
        guard let anchor else { return }
        let size = host.fittingSize
        let a = anchor.frame
        let screen = (anchor.screen ?? NSScreen.main)?.visibleFrame ?? a
        var x = a.midX - size.width / 2
        var y = a.minY - size.height + 12
        x = min(max(x, screen.minX), screen.maxX - size.width)
        if y < screen.minY { y = screen.minY }
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
}
