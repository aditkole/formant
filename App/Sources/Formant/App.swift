import AppKit
import AVFoundation
import ApplicationServices
import ServiceManagement

// MARK: - History (local only)

enum History {
    static let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Formant", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    static let file = dir.appendingPathComponent("history.jsonl")
    private static let q = DispatchQueue(label: "history", qos: .utility)

    static func append(_ entry: [String: Any]) {
        q.async {
            var e = entry
            e["ts"] = ISO8601DateFormatter().string(from: Date())
            guard var line = try? JSONSerialization.data(withJSONObject: e, options: [.sortedKeys]) else { return }
            line.append(0x0A)
            if let h = try? FileHandle(forWritingTo: file) { h.seekToEndOfFile(); h.write(line); try? h.close() }
            else { try? line.write(to: file) }
        }
    }
}

enum Permissions {
    static var mic: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    static var inputMonitoring: Bool { CGPreflightListenEventAccess() }
    static var accessibility: Bool { AXIsProcessTrusted() }
    static var summary: String { "mic=\(mic) inputMonitoring=\(inputMonitoring) accessibility=\(accessibility)" }
}

// MARK: - Dictation controller

@MainActor
final class Dictation {
    enum Phase { case loading, idle, recording, finishing, failed(String) }
    private(set) var phase: Phase = .loading
    private(set) var lastText: String?
    var onChange: (() -> Void)?

    let hud = HUD()
    let hotkey: HotkeyMonitor
    private let transcriber = Transcriber(locale: Locale(identifier: "en-US"))
    private let router = AudioRouter()
    private var audio: AudioCapture?
    private var sessionTask: Task<TakeSession?, Never>?

    private var take = 0   // so words from an earlier take can't reach the pill
    private var tDown = 0.0
    private var tEngine: Double?
    private var targetApp: String?
    private var heldWatch: Timer?

    /// Test mode: no paste, no global hotkey; driven by `--stress`.
    let dryRun: Bool
    static let maxTakeSeconds = 600.0

    init(dryRun: Bool = false) {
        self.dryRun = dryRun
        let saved = UserDefaults.standard.string(forKey: "hotkey")
        hotkey = HotkeyMonitor(key: HotkeyMonitor.choices.first { $0.id == saved } ?? HotkeyMonitor.choices[0])
        hotkey.onDown = { [weak self] in self?.keyDown() }
        hotkey.onUp = { [weak self] in self?.keyUp() }
        hotkey.onCancel = { [weak self] reason in self?.cancel(reason) }
    }

    func setHotkey(_ k: HotkeyMonitor.Key) {
        hotkey.key = k
        UserDefaults.standard.set(k.id, forKey: "hotkey")
        Log.write("hotkey: set to \(k.name)")
        onChange?()
    }

    var isIdle: Bool { if case .idle = phase { return true }; return false }
    var isReady: Bool { if case .loading = phase { return false }; return true }
    var audioForTest: AudioCapture? { audio }

    func start() {
        if !dryRun { hotkey.start() }
        Task {
            do {
                let t = now()
                try await transcriber.load()
                guard let format = transcriber.format else { throw NSError(domain: "Formant", code: 2) }
                let router = self.router, hudModel = hud.model
                audio = AudioCapture(analyzerFormat: format,
                                     onBuffer: { b in router.push(b) },
                                     onLevel: { lvl in DispatchQueue.main.async { hudModel.level = lvl } })
                phase = .idle
                Log.write(String(format: "ready: speech model loaded in %.0f ms", (now() - t) * 1000))
            } catch {
                phase = .failed("Speech model unavailable")
                Log.write("load failed: \(error)")
            }
            onChange?()
        }
    }

    func keyDown() {
        if case .loading = phase { hud.show(.message("Warming up…"), hideAfter: 1); return }
        guard case .idle = phase, let audio else { return }
        guard Permissions.mic else {
            hud.show(.message("Allow the microphone — click the menu bar icon"), hideAfter: 2.5); return
        }
        phase = .recording
        tDown = now(); tEngine = nil; take += 1
        targetApp = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        hud.show(.listening)
        onChange?()
        startHeldWatch()
        // Start the mic right away; buffers wait in the router until the (normally pre-built) session attaches.
        router.detach()
        let router = self.router, transcriber = self.transcriber, take = self.take
        sessionTask = Task {
            do {
                let s = try await transcriber.begin()
                await s.watch { words in
                    DispatchQueue.main.async { if self.take == take { self.hud.hear(words) } }
                }
                router.attach(s)
                return s
            } catch {
                Log.write("asr: could not start a session: \(error)")
                return nil
            }
        }
        audio.start { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let t): self.tEngine = t
                case .failure(let e):
                    Log.write("audio: start failed: \(e)")
                    self.discardTake()
                    self.hud.show(.message("Mic didn't start"), hideAfter: 2)
                }
            }
        }
    }

    func keyUp() {
        guard case .recording = phase, let audio else { return }
        stopHeldWatch()
        let tUp = now()
        if tUp - tDown < 0.25 { discardTake(); return }   // a tap, not a hold
        phase = .finishing
        hud.show(.finishing)
        onChange?()
        let tDown = self.tDown, tEngine = self.tEngine, app = targetApp
        let sessionTask = self.sessionTask, router = self.router
        audio.stop(after: tUp) { tailAt in
            Task {
                var text = ""
                if let s = await Self.value(of: sessionTask, timeout: 4) {
                    router.detach()
                    text = await s.finish()
                } else {
                    router.detach()
                    Log.write("asr: no session for this take (startup timed out or failed)")
                }
                let tText = now()
                let firstSample = audio.firstSampleTime
                let peak = Double(audio.peakLevel)
                await MainActor.run {
                    self.deliver(text, timings: [
                        "down_to_engine_s": tEngine.map { $0 - tDown } as Any,
                        "down_to_first_sample_s": firstSample.map { $0 - tDown } as Any,
                        "tail_s": tailAt - tUp,
                        "finalize_s": tText - tailAt,
                        "up_to_text_s": tText - tUp,
                        "held_s": tUp - tDown,
                        "peak_rms": peak,
                    ], tUp: tUp, app: app)
                }
            }
        }
    }

    private func deliver(_ text: String, timings: [String: Any], tUp: Double, app: String?) {
        transcriber.prepareNext()
        var entry = timings
        entry["app"] = app ?? ""
        entry["text"] = text
        func finish(_ outcome: String) {
            let f = { (k: String) in (entry[k] as? Double).map { String(format: "%.0f", $0 * 1000) } ?? "-" }
            let peak = (entry["peak_rms"] as? Double).map { String(format: "%.4f", $0) } ?? "-"
            Log.write("take: peak level \(peak), held \(f("held_s")) ms, down→sample \(f("down_to_first_sample_s")) ms, up→text \(f("up_to_text_s")) ms, up→pasted \(f("up_to_pasted_s")) ms, \(text.count) chars, \(outcome), app \(app ?? "?")")
            History.append(entry)
            phase = .idle
            onChange?()
        }
        if dryRun { entry["outcome"] = "dryrun"; hud.hide(); finish("dryrun"); return }
        guard !text.isEmpty else {
            entry["outcome"] = "empty"
            hud.show(.message("Didn't catch that"), hideAfter: 1.2)
            finish("empty"); return
        }
        lastText = text
        // Trailing space so the next take doesn't run into this one.
        PasteTransaction.insert(text + " ") { [weak self] outcome, readLatency in
            guard let self else { return }
            entry["outcome"] = outcome.rawValue
            entry["paste_read_s"] = readLatency as Any
            entry["up_to_pasted_s"] = now() - tUp
            switch outcome {
            case .pasted, .pastedUnverified:
                hud.hide()
            case .copiedOnly:
                hud.show(.message(Permissions.accessibility ? "Copied — press ⌘V" : "Copied — allow Accessibility to auto-paste"), hideAfter: 2.5)
            case .clipboardChanged:
                hud.show(.message("Clipboard changed — use Paste Last"), hideAfter: 2.5)
            }
            finish(outcome.rawValue)
        }
    }

    func cancel(_ reason: String) {
        guard case .recording = phase else { return }
        Log.write("take: cancelled (\(reason))")
        discardTake()
    }

    /// Stop the mic and throw the take away.
    private func discardTake() {
        guard let audio else { return }
        stopHeldWatch()
        audio.cancel()
        router.detach()
        hud.hide()
        phase = .finishing
        let sessionTask = self.sessionTask
        Task {
            if let s = await Self.value(of: sessionTask, timeout: 4) { await s.cancel() }
            self.transcriber.prepareNext()
            self.phase = .idle
            self.onChange?()
        }
    }

    /// Backstop for a lost key-up (event taps get no events during Secure Input, or macOS can
    /// disable the tap): if the key is no longer physically down, end the take. Also caps length.
    private func startHeldWatch() {
        heldWatch?.invalidate()
        var missed = 0
        heldWatch = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, case .recording = self.phase else { return }
                if now() - self.tDown > Self.maxTakeSeconds {
                    Log.write("take: hit the \(Int(Self.maxTakeSeconds)) s limit"); self.hotkey.resetHeld(); self.keyUp(); return
                }
                if self.dryRun { return }
                if CGEventSource.flagsState(.combinedSessionState).contains(self.hotkey.key.flag) { missed = 0; return }
                missed += 1
                if missed >= 3 { Log.write("take: key-up was never delivered; ending take"); self.hotkey.resetHeld(); self.keyUp() }
            }
        }
    }

    private func stopHeldWatch() { heldWatch?.invalidate(); heldWatch = nil }

    /// Await a task's value, giving up after `timeout` (a late value is cancelled, not leaked).
    static func value(of task: Task<TakeSession?, Never>?, timeout: Double) async -> TakeSession? {
        guard let task else { return nil }
        final class Once: @unchecked Sendable {
            let l = NSLock(); var done = false
            func claim() -> Bool { l.withLock { if done { return false }; done = true; return true } }
        }
        let once = Once()
        return await withCheckedContinuation { (c: CheckedContinuation<TakeSession?, Never>) in
            Task {
                let v = await task.value
                if once.claim() { c.resume(returning: v) } else { await v?.cancel() }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9))
                if once.claim() { c.resume(returning: nil) }
            }
        }
    }

    func repasteLast() {
        guard let t = lastText, case .idle = phase else { return }
        PasteTransaction.insert(t + " ") { _, _ in }
    }
}

// MARK: - Menu bar

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private var dictation: Dictation!
    private var selfTest: SelfTest?
    private var demoHUD: HUD?

    func applicationDidFinishLaunching(_ n: Notification) {
        let args = CommandLine.arguments
        Log.write("launch \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "?") args=\(args.dropFirst()) \(Permissions.summary)")
        if args.contains("--hud-demo") {
            // Plays the HUD with a fake voice and words arriving in bursts, as the model sends them.
            let script = "So I was thinking about the plan for next week and I want to move the design review to Thursday afternoon then we can spend Friday morning fixing whatever comes up".split(separator: " ").map(String.init)
            let hud = HUD()
            demoHUD = hud
            hud.show(.listening)
            var t = 0.0
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { timer in
                t += 0.05
                MainActor.assumeIsolated {
                    hud.model.level = Float(0.02 + 0.03 * abs(sin(t * 5)))
                    if Int((t * 20).rounded()) % 20 == 0 { hud.hear(Array(script.prefix(Int(t * 3)))) }
                    if t > 11 { timer.invalidate(); hud.show(.finishing); hud.hide() }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 12.5) { NSApp.terminate(nil) }
            return
        }
        if let i = args.firstIndex(of: "--stress") {
            let n = i + 1 < args.count ? Int(args[i + 1]) ?? 100 : 100
            Task { await StressTest(iterations: n).run() }
            return
        }
        if let i = args.firstIndex(of: "--selftest") {
            let rest = Array(args[(i + 1)...])
            selfTest = SelfTest(args: rest)
            Task { await selfTest?.run() }
            return
        }

        dictation = Dictation()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        dictation.onChange = { [weak self] in self?.refreshIcon() }
        dictation.hotkey.onNeedsRelaunch = { [weak self] in self?.relaunch(reason: "Input Monitoring granted but event tap unavailable") }
        refreshIcon()
        requestPermissions()
        enableLaunchAtLoginOnFirstRun()
        dictation.start()
        // Permission changes don't notify us; keep the icon honest.
        let t = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshIcon() }
        }
        t.tolerance = 3   // let macOS coalesce this wake-up with others
    }

    private func requestPermissions() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { ok in Log.write("permission: microphone \(ok ? "granted" : "denied")") }
        }
        if !Permissions.inputMonitoring { CGRequestListenEventAccess() }
        if !Permissions.accessibility {
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        }
    }

    private var needsSetup: Bool { !Permissions.mic || !Permissions.inputMonitoring || !Permissions.accessibility }

    private var lastIcon = ""

    private func refreshIcon() {
        guard let button = item?.button else { return }
        var warn = false
        var tint: NSColor?
        var dim = false
        switch dictation.phase {
        case .recording: tint = .systemRed
        case .finishing: tint = .secondaryLabelColor
        case .loading: dim = true
        case .failed: warn = true
        case .idle: if needsSetup || !dictation.hotkey.isRunning { warn = true }
        }
        let key = "\(warn)|\(tint?.description ?? "-")|\(dim)"
        guard key != lastIcon else { return }   // only touch the menu bar when something changed
        lastIcon = key
        button.image = warn ? NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Formant needs attention")
            : PillIcon.image
        button.contentTintColor = tint
        button.appearsDisabled = dim
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status: String
        switch dictation.phase {
        case .loading: status = "Warming up…"
        case .failed(let e): status = e
        default: status = "Hold \(dictation.hotkey.key.name) to talk"
        }
        menu.addItem(disabled(status))

        if needsSetup || !dictation.hotkey.isRunning {
            menu.addItem(.separator())
            if !Permissions.mic { menu.addItem(action("Allow Microphone…", #selector(openMic))) }
            if !Permissions.inputMonitoring { menu.addItem(action("Allow Input Monitoring…", #selector(openInputMonitoring))) }
            else if !dictation.hotkey.isRunning { menu.addItem(action("Restart to Enable Hotkey", #selector(restartForHotkey))) }
            if !Permissions.accessibility { menu.addItem(action("Allow Accessibility (for pasting)…", #selector(openAccessibility))) }
        }
        menu.addItem(.separator())

        let repaste = action("Paste Last Dictation", #selector(repaste))
        repaste.isEnabled = dictation.lastText != nil
        menu.addItem(repaste)

        let keyMenu = NSMenu()
        for k in HotkeyMonitor.choices {
            let mi = action(k.name, #selector(pickKey(_:)))
            mi.representedObject = k.id
            mi.state = k == dictation.hotkey.key ? .on : .off
            keyMenu.addItem(mi)
        }
        let keyItem = NSMenuItem(title: "Hotkey", action: nil, keyEquivalent: "")
        keyItem.submenu = keyMenu
        menu.addItem(keyItem)

        let micMenu = NSMenu()
        for (title, m) in [("Automatic", AudioDevices.Mode.automatic), ("System Default", AudioDevices.Mode.systemDefault)] {
            let mi = action(title, #selector(pickMic(_:)))
            mi.representedObject = m.rawValue
            mi.state = AudioDevices.mode == m ? .on : .off
            if m == .automatic { mi.toolTip = "Uses the Mac's built-in mic when your default mic is Bluetooth, so headphones keep full audio quality." }
            micMenu.addItem(mi)
        }
        if let c = AudioDevices.choose() {
            micMenu.addItem(.separator())
            micMenu.addItem(disabled("Using \(c.name)"))
        }
        let micItem = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        micItem.submenu = micMenu
        menu.addItem(micItem)

        let login = action("Launch at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: nil, keyEquivalent: ""); mi.isEnabled = false; return mi
    }

    private func action(_ title: String, _ sel: Selector) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: sel, keyEquivalent: ""); mi.target = self; return mi
    }

    private func openPane(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
    }
    @objc private func openMic() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        } else { openPane("Privacy_Microphone") }
    }
    @objc private func openInputMonitoring() { CGRequestListenEventAccess(); openPane("Privacy_ListenEvent") }
    @objc private func openAccessibility() { openPane("Privacy_Accessibility") }
    @objc private func restartForHotkey() { relaunch(reason: "user asked", force: true) }

    @objc private func pickKey(_ sender: NSMenuItem) {
        if let k = HotkeyMonitor.choices.first(where: { $0.id == sender.representedObject as? String }) { dictation.setHotkey(k) }
    }
    @objc private func repaste() { dictation.repasteLast() }
    @objc private func pickMic(_ sender: NSMenuItem) {
        guard let m = AudioDevices.Mode(rawValue: sender.representedObject as? String ?? "") else { return }
        AudioDevices.mode = m
        Log.write("microphone mode: \(m.rawValue)")
        dictation.audioForTest?.refreshDevice()
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { Log.write("login item: \(error)") }
    }

    private func enableLaunchAtLoginOnFirstRun() {
        guard !UserDefaults.standard.bool(forKey: "loginItemConfigured.formant") else { return }
        UserDefaults.standard.set(true, forKey: "loginItemConfigured.formant")
        do { try SMAppService.mainApp.register(); Log.write("login item: enabled on first run") }
        catch { Log.write("login item: \(error)") }
    }

    /// Relaunch once (not in a loop) when a permission only takes effect in a new process.
    private func relaunch(reason: String, force: Bool = false) {
        let last = UserDefaults.standard.double(forKey: "lastRelaunch")
        guard force || Date().timeIntervalSince1970 - last > 120 else { Log.write("relaunch skipped (recent): \(reason)"); return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "lastRelaunch")
        Log.write("relaunching: \(reason)")
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}
