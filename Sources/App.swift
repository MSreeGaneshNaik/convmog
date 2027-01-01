import AppKit
import ServiceManagement


@main
@MainActor
enum ConvmogMain {
    static func main() {
        if CommandLine.arguments.contains("--selftest") { exit(SelfTest.run() ? 0 : 1) }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private let watcher: DragWatcher
    private let wheel: WheelController
    private let hud: HUD
    private let work = DispatchQueue(label: "convmog.work", qos: .userInitiated)
    private var lastOutputs: [URL] = []
    private var queue: [(id: Int, title: String, subtitle: String)] = []
    private var nextID = 0
    private var quitWhenDone = false
    private var termSignal: DispatchSourceSignal?
    private var awake: NSObjectProtocol?

    override init() {
        watcher = DragWatcher()
        wheel = WheelController()
        hud = HUD()
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Watching for Shift-drags")
        buildStatusItem()
        watcher.onShow = { [weak self] urls, tools, point in self?.openWheel(urls, tools: tools, at: point) }
        watcher.onModeChange = { [weak self] tools in self?.wheel.setToolsMode(tools) }
        watcher.onEnd = { [weak self] in self?.wheel.dismissAfterDrag() }
        watcher.onPromise = { [weak self] in self?.note(.info, "Drop it in Finder first", "This file only arrives when it's dropped") }
        wheel.onPick = { [weak self] action, urls in self?.run(action, on: urls) }
        hud.onClick = { [weak self] in self?.revealLast() }
        watcher.start()
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { Task { @MainActor in NSApp.terminate(nil) } }
        term.resume()
        termSignal = term

        if !UserDefaults.standard.bool(forKey: "convmog.welcomed") {
            UserDefaults.standard.set(true, forKey: "convmog.welcomed")
            hud.show(.info, title: "Convmog is ready", subtitle: "Hold ⇧ while dragging any file")
        }
    }


    private func openWheel(_ urls: [URL], tools: Bool, at point: NSPoint) {
        let convert = Catalog.actions(for: urls, tools: false)
        let toolActions = Catalog.actions(for: urls, tools: true)
        guard !convert.isEmpty || !toolActions.isEmpty else { return }
        wheel.show(urls: urls, convert: convert, tools: toolActions, toolsMode: tools, at: point)
        if convert.isEmpty, Catalog.wantsFFmpeg(urls) {
            note(.info, "More formats with ffmpeg", "brew install ffmpeg")
        }
    }

    private func note(_ state: HUD.State, _ title: String, _ subtitle: String) {
        hud.show(state, title: title, subtitle: subtitle)
        showNextJob(after: HUD.hold(state) ?? 0)
    }


    private func run(_ action: Action, on urls: [URL]) {
        if let folder = urls.map({ $0.deletingLastPathComponent() }).first(where: { !FileManager.default.isWritableFile(atPath: $0.path) }) {
            return note(.error, "Can't save next to the original", "\(folder.lastPathComponent) is read-only")
        }
        switch action.work {
        case .now(let job): start(job, action.verb, on: urls)
        case .ask(let ask): ask(urls) { [weak self] chosen, job in self?.start(job, action.verb, on: chosen) }
        }
    }

    private func start(_ job: @escaping Job, _ verb: String, on urls: [URL]) {
        nextID += 1
        queue.append((nextID, verb, Self.describe(urls)))
        if queue.count == 1 { hud.show(.working, title: verb, subtitle: Self.describe(urls)) }
        let before = Self.bytes(urls)
        work.async {
            let result = Result { try job(urls) }
            Engine.forgetClaims()
            Task { @MainActor in self.finish(result, before: before) }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let job = queue.first else { return .terminateNow }
        quitWhenDone = true
        hud.show(.working, title: "Finishing before quitting", subtitle: queue.count == 1 ? job.title : "\(queue.count) jobs left")
        return .terminateLater
    }

    private func finish(_ result: Result<[URL], Error>, before: Int64) {
        if !queue.isEmpty { queue.removeFirst() }
        defer {
            if quitWhenDone && queue.isEmpty { NSApp.reply(toApplicationShouldTerminate: true) } else { showNextJob() }
        }
        switch result {
        case .success(let outputs):
            lastOutputs = outputs
            let title = outputs.count == 1 ? outputs[0].lastPathComponent : "\(outputs.count) files ready"
            var subtitle = "Click to show in Finder"
            let after = Self.bytes(outputs)
            if before > 0, after > 0 {
                let f = ByteCountFormatter()
                f.countStyle = .file
                let change = Int(((Double(after) / Double(before) - 1) * 100).rounded())
                let delta = change == 0 ? "" : (change < 0 ? "  ·  \(change)%" : "  ·  +\(change)%")
                subtitle = "\(f.string(fromByteCount: before)) → \(f.string(fromByteCount: after))\(delta)"
            }
            hud.show(.done, title: title, subtitle: subtitle)
            if UserDefaults.standard.object(forKey: "convmog.sounds") as? Bool ?? true {
                let s = NSSound(named: "Pop")
                s?.volume = 0.35
                s?.play()
            }
        case .failure(let error):
            if let partial = error as? PartialFailure, !partial.made.isEmpty { lastOutputs = partial.made }
            hud.show(.error, title: "Couldn't finish that", subtitle: error.localizedDescription)
        }
    }

    private func showNextJob(after delay: Double = 1.6) {
        guard let next = queue.first else { return }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            if self.queue.first?.id == next.id { self.hud.show(.working, title: next.title, subtitle: next.subtitle) }
        }
    }

    private static func describe(_ urls: [URL]) -> String {
        urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) files"
    }

    private static func bytes(_ urls: [URL]) -> Int64 {
        var total: Int64 = 0
        for u in urls {
            guard let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]) else { return 0 }
            if v.isDirectory == true { return 0 }
            total += Int64(v.fileSize ?? 0)
        }
        return total
    }

    @objc private func revealLast() {
        guard !lastOutputs.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(lastOutputs)
    }


    private var menuChoice: (urls: [URL], actions: [Action]) = ([], [])

    @objc func convertFiles(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>?) {
        let urls = (pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        let convert = Catalog.actions(for: urls, tools: false), tools = Catalog.actions(for: urls, tools: true)
        guard !convert.isEmpty || !tools.isEmpty else { return }
        menuChoice = (urls, convert + tools)
        let menu = NSMenu()
        for (i, a) in menuChoice.actions.enumerated() {
            if i == convert.count, i > 0 { menu.addItem(.separator()) }
            let title = a.symbol == nil ? "\(a.label) — \(a.detail)" : a.label
            let item = NSMenuItem(title: title, action: #selector(pickFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.image = a.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            menu.addItem(item)
        }
        NSApp.activate(ignoringOtherApps: true)
        _ = menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc private func pickFromMenu(_ item: NSMenuItem) {
        guard menuChoice.actions.indices.contains(item.tag) else { return }
        run(menuChoice.actions[item.tag], on: menuChoice.urls)
    }


    static let installLine = "curl -fsSL https://raw.githubusercontent.com/MSreeGaneshNaik/convmog/main/install.sh | bash"

    @objc private func checkForUpdates() {
        hud.show(.working, title: "Checking for updates", subtitle: "github.com/MSreeGaneshNaik/convmog")
        let refs = URL(string: "https://github.com/MSreeGaneshNaik/convmog.git/info/refs?service=git-upload-pack")!
        URLSession.shared.dataTask(with: URLRequest(url: refs, timeoutInterval: 15)) { data, response, _ in
            let ok = (response as? HTTPURLResponse)?.statusCode == 200
            guard ok, let latest = data.flatMap({ AppDelegate.mainCommit(in: String(decoding: $0, as: UTF8.self)) }) else {
                Task { @MainActor in self.showUpdate(nil, newest: nil) }
                return
            }
            let plist = URL(string: "https://raw.githubusercontent.com/MSreeGaneshNaik/convmog/\(latest)/Resources/Info.plist")!
            URLSession.shared.dataTask(with: URLRequest(url: plist, timeoutInterval: 15)) { data, _, _ in
                let info = data.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
                let newest = info?["CFBundleShortVersionString"] as? String
                Task { @MainActor in self.showUpdate(latest, newest: newest) }
            }.resume()
        }.resume()
    }

    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?" }

    nonisolated static func mainCommit(in refs: String) -> String? {
        refs.range(of: "[0-9a-f]{40}(?= refs/heads/main\\n)", options: .regularExpression).map { String(refs[$0]) }
    }

    private func showUpdate(_ latest: String?, newest: String?) {
        guard let latest = latest, latest.count == 40 else {
            return note(.error, "Couldn't reach GitHub", "Check your connection and try again")
        }
        let mine = Bundle.main.object(forInfoDictionaryKey: "ConvmogCommit") as? String ?? ""
        if mine.hasPrefix(latest) { return note(.info, "Convmog is up to date", "Version \(Self.version)") }
        let alert = NSAlert()
        alert.messageText = newest.map { $0 == Self.version ? "A newer build of Convmog \($0) is available" : "Convmog \($0) is available" }
            ?? "A new version of Convmog is available"
        alert.informativeText = "You have version \(Self.version). Convmog rebuilds itself in Terminal, which takes about a minute. Anything converting now finishes first."
        alert.addButton(withTitle: "Update")
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return note(.info, "Update skipped", "Check for Updates… any time") }
        if let script = Self.writeUpdateScript(), NSWorkspace.shared.open(script) {
            return note(.info, "Updating in Terminal", "Convmog quits and reopens by itself")
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.installLine, forType: .string)
        note(.info, "Install line copied", "Couldn't open Terminal, so paste it there")
    }

    static func writeUpdateScript() -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Update Convmog.command")
        try? FileManager.default.removeItem(at: url)
        let body = Data("#!/bin/bash\n\(installLine)\n".utf8)
        return FileManager.default.createFile(atPath: url.path, contents: body, attributes: [.posixPermissions: 0o755]) ? url : nil
    }


    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = Mark.image(side: 16)
        }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(Self.note("Hold ⇧ while dragging a file"))
        menu.addItem(Self.note("Add ⌥ to switch to tools"))
        menu.addItem(.separator())
        menu.addItem(Self.note(Engine.ffmpeg != nil ? "Engines: macOS + ffmpeg" : "Engines: macOS built-ins"))
        if Engine.ffmpeg == nil { menu.addItem(Self.note("brew install ffmpeg for MP3, WebM, MKV…")) }
        let built = (Bundle.main.object(forInfoDictionaryKey: "ConvmogBuilt") as? Date)
            .map { " · built " + DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .none) } ?? ""
        menu.addItem(Self.note("Version \(Self.version)\(built)"))
        menu.addItem(.separator())

        let reveal = NSMenuItem(title: "Show Last Result", action: lastOutputs.isEmpty ? nil : #selector(revealLast), keyEquivalent: "")
        reveal.target = self
        menu.addItem(reveal)

        let sounds = NSMenuItem(title: "Play Sound When Done", action: #selector(toggleSounds), keyEquivalent: "")
        sounds.target = self
        sounds.state = (UserDefaults.standard.object(forKey: "convmog.sounds") as? Bool ?? true) ? .on : .off
        menu.addItem(sounds)

        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        let about = NSMenuItem(title: "About Convmog", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)

        let update = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        update.target = self
        menu.addItem(update)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Convmog", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc private func showAbout() {
        let repo = "https://github.com/MSreeGaneshNaik/convmog"
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: NSAttributedString(string: repo, attributes: [.link: URL(string: repo)!, .font: NSFont.systemFont(ofSize: 11)]),
        ])
    }

    private static func note(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func toggleSounds() {
        let on = UserDefaults.standard.object(forKey: "convmog.sounds") as? Bool ?? true
        UserDefaults.standard.set(!on, forKey: "convmog.sounds")
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        if service.status == .requiresApproval { return SMAppService.openSystemSettingsLoginItems() }
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            if service.status == .requiresApproval { return SMAppService.openSystemSettingsLoginItems() }
            hud.show(.error, title: "Couldn't change login setting", subtitle: error.localizedDescription)
        }
    }
}


@MainActor
enum Palette {
    nonisolated static func hex(_ v: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255,
                green: CGFloat((v >> 8) & 0xFF) / 255,
                blue: CGFloat(v & 0xFF) / 255,
                alpha: alpha)
    }
    static let text = hex(0x1D1D1F)
    static let muted = hex(0x5E5E63)
    static let saffron = hex(0xFF8A1F)
    static let saffronInk = hex(0x1A1206)
    static let inkText = NSColor.white
    static let well = NSColor.black
    static let rim = NSColor(white: 1, alpha: 0.3)
    static let lens = NSColor(white: 1, alpha: 0.5)
    static let lensHover = NSColor(white: 1, alpha: 0.72)
    static let positive = hex(0x2FA866)
    static let negative = hex(0xD93A56)
}


enum Mark {
    static let petals = [
        "M 0 0 C 35.346 0 64 28.654 64 64 L 64 128 C 28.654 128 0 99.346 0 64 Z",
        "M 192 64 C 192 99.346 163.346 128 128 128 C 92.654 128 64 99.346 64 64 L 64 0 C 99.346 0 128 28.654 128 64 C 128 28.654 156.654 0 192 0 Z",
        "M 256 64 C 256 99.346 227.346 128 192 128 L 192 64 C 192 28.654 220.654 0 256 0 Z",
        "M 64 192 C 64 227.346 35.346 256 0 256 L 0 192 C 0 156.654 28.654 128 64 128 Z",
        "M 128 128 C 163.346 128 192 156.654 192 192 L 192 256 C 156.654 256 128 227.346 128 192 C 128 227.346 99.346 256 64 256 L 64 192 C 64 156.654 92.654 128 128 128 Z",
        "M 192 128 C 227.346 128 256 156.654 256 192 L 256 256 C 220.654 256 192 227.346 192 192 Z",
    ]

    static func path(side: CGFloat) -> NSBezierPath {
        let s = side / 256, path = NSBezierPath()
        for d in petals {
            let t = d.split(separator: " ").map(String.init)
            var i = 0
            func point() -> NSPoint {
                defer { i += 2 }
                return NSPoint(x: CGFloat(Double(t[i])!) * s, y: CGFloat(Double(t[i + 1])!) * s)
            }
            while i < t.count {
                let command = t[i]
                i += 1
                switch command {
                case "M": path.move(to: point())
                case "L": path.line(to: point())
                case "C":
                    let c1 = point(), c2 = point()
                    path.curve(to: point(), controlPoint1: c1, controlPoint2: c2)
                default: path.close()
                }
            }
        }
        return path
    }

    static func image(side: CGFloat, color: NSColor? = nil) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            (color ?? .black).setFill()
            Mark.path(side: rect.width).fill()
            return true
        }
        image.isTemplate = color == nil
        image.accessibilityDescription = "Convmog"
        return image
    }
}


@MainActor
enum Motion {
    static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    static func spring(_ keyPath: String, from: Any?, to: Any, response: Double = 0.32, damping: Double = 1.0) -> CAAnimation {
        let a = CASpringAnimation(keyPath: keyPath)
        a.mass = 1
        a.stiffness = pow(2 * .pi / response, 2)
        a.damping = 4 * .pi * damping / response
        a.fromValue = from
        a.toValue = to
        a.duration = a.settlingDuration
        return a
    }

    static func fade(_ keyPath: String, from: Any?, to: Any, duration: Double = 0.14) -> CAAnimation {
        let a = CABasicAnimation(keyPath: keyPath)
        a.fromValue = from
        a.toValue = to
        a.duration = duration
        a.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
        return a
    }

    static func animate(_ layer: CALayer, _ keyPath: String, to value: Any, spring: Bool = true, response: Double = 0.32, damping: Double = 1.0, duration: Double = 0.14) {
        let from = layer.presentation()?.value(forKeyPath: keyPath) ?? layer.value(forKeyPath: keyPath)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(value, forKeyPath: keyPath)
        CATransaction.commit()
        let anim = (spring && !reduced)
            ? Motion.spring(keyPath, from: from, to: value, response: response, damping: damping)
            : Motion.fade(keyPath, from: from, to: value, duration: duration)
        layer.add(anim, forKey: keyPath)
    }

    static func still(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }
}
