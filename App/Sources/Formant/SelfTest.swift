import AppKit
import AVFoundation

/// Hidden test mode: `open -n Formant.app --args --selftest [--idle SECONDS] FILE.wav`
/// Exercises the real pipeline without a person at the keyboard and writes
/// ~/Library/Application Support/Formant/selftest.json, then quits.
///
/// 1. A take on a pre-built session that has sat idle for `--idle` seconds (the app's normal state).
/// 2. A take on a freshly pre-built session.
/// 3. An empty take (no audio) — must not hang.
/// 4. The mic: start, ~1 s of capture, stop (only if mic access is granted).
/// 5. Paste into a text view in a window of our own, then check the clipboard was restored.
@MainActor
final class SelfTest {
    private var wav = ""
    private var idle = 0.0
    private var results: [String: Any] = [:]

    init(args: [String]) {
        var a = args[...]
        while let x = a.popFirst() {
            if x == "--idle", let v = a.popFirst() { idle = Double(v) ?? 0 } else { wav = x }
        }
    }

    func run() async {
        results["permissions"] = ["mic": Permissions.mic, "input_monitoring": Permissions.inputMonitoring,
                                  "accessibility": Permissions.accessibility]
        let tr = Transcriber(locale: Locale(identifier: "en-US"))
        do {
            var t = now()
            try await tr.load()
            results["load_s"] = now() - t
            guard let format = tr.format else { throw NSError(domain: "selftest", code: 1) }
            let chunks = try Self.loadChunks(wav, to: format)
            results["audio_s"] = chunks.reduce(0.0) { $0 + Double($1.frameLength) } / format.sampleRate

            Log.write("selftest: idling \(idle) s with a pre-built session")
            try await Task.sleep(nanoseconds: UInt64(idle * 1e9))
            results["take_after_idle"] = try await take(tr, chunks)
            tr.prepareNext()
            try await Task.sleep(nanoseconds: 500_000_000)
            results["take_fresh"] = try await take(tr, chunks)
            tr.prepareNext()
            try await Task.sleep(nanoseconds: 500_000_000)

            t = now()
            let s = try await tr.begin()
            let emptyText = await s.finish()
            results["empty_take"] = ["secs": now() - t, "text": emptyText]
            tr.prepareNext()

            results["mic"] = await micCheck(format: format)
            // No automated paste check: macOS won't reliably let a background app take focus, so the
            // ⌘V could land in whatever app is in front (it did once). Paste is verified by real use.
        } catch {
            results["error"] = "\(error)"
        }
        let out = History.dir.appendingPathComponent("selftest.json")
        if let d = try? JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]) { try? d.write(to: out) }
        Log.write("selftest: done → \(out.path)")
        NSApp.terminate(nil)
    }

    private func take(_ tr: Transcriber, _ chunks: [AVAudioPCMBuffer]) async throws -> [String: Any] {
        let router = AudioRouter()
        let t0 = now()
        let s = try await tr.begin()
        let begin = now() - t0
        let idleFor = Date().timeIntervalSince(s.builtAt)
        router.attach(s)
        let start = now()
        var fed = 0.0
        for c in chunks {   // real-time pace, like the mic
            fed += Double(c.frameLength) / c.format.sampleRate
            let wait = start + fed - now()
            if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            router.push(c)
        }
        let tUp = now()
        router.detach()
        let text = await s.finish()
        return ["begin_s": begin, "session_idle_s": idleFor, "up_to_text_s": now() - tUp, "text": text]
    }

    private func micCheck(format: AVAudioFormat) async -> [String: Any] {
        guard Permissions.mic else { return ["skipped": "no mic permission"] }
        final class Counter: @unchecked Sendable { let l = NSLock(); var frames = 0 }
        let counter = Counter()
        let cap = AudioCapture(analyzerFormat: format,
                               onBuffer: { b in counter.l.withLock { counter.frames += Int(b.frameLength) } },
                               onLevel: { _ in })
        let tDown = now()
        let started: Double? = await withCheckedContinuation { c in
            cap.start { r in c.resume(returning: try? r.get()) }
        }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let tUp = now()
        let tail: Double = await withCheckedContinuation { c in cap.stop(after: tUp) { c.resume(returning: $0) } }
        var r: [String: Any] = ["frames_in_analyzer_format": counter.l.withLock { counter.frames },
                                "tail_s": tail - tUp]
        if let started { r["down_to_engine_s"] = started - tDown }
        if let fs = cap.firstSampleTime { r["down_to_first_sample_s"] = fs - tDown }
        return r
    }

    private func pasteCheck(text: String) async -> [String: Any] {
        guard Permissions.accessibility else { return ["skipped": "no Accessibility permission"] }
        let win = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 420, height: 160),
                           styleMask: [.titled], backing: .buffered, defer: false)
        win.title = "Formant self-test"
        let tv = NSTextView(frame: win.contentView!.bounds)
        win.contentView!.addSubview(tv)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(tv)
        try? await Task.sleep(nanoseconds: 800_000_000)

        // Never paste into someone else's app: macOS may refuse to bring our window forward.
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        guard frontmost == Bundle.main.bundleIdentifier, win.isKeyWindow else {
            win.orderOut(nil)
            return ["skipped": "test window could not become frontmost (frontmost: \(frontmost))"]
        }
        let sentinel = "selftest-sentinel-\(Int.random(in: 1000...9999))"
        PasteTransaction.copyPlain(sentinel)
        let (outcome, latency): (PasteTransaction.Outcome, Double?) = await withCheckedContinuation { c in
            PasteTransaction.insert(text) { o, l in c.resume(returning: (o, l)) }
        }
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        let restored = NSPasteboard.general.string(forType: .string) == sentinel
        let landed = tv.string.contains(text)
        win.orderOut(nil)
        return ["outcome": outcome.rawValue, "read_latency_s": latency as Any, "text_landed": landed,
                "clipboard_restored": restored, "frontmost_during_test": frontmost]
    }

    static func loadChunks(_ path: String, to format: AVAudioFormat) throws -> [AVAudioPCMBuffer] {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let conv = Converter(to: format)
        let n = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
        var out: [AVAudioPCMBuffer] = []
        while file.framePosition < file.length {
            let b = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: n)!
            try file.read(into: b, frameCount: n)
            if b.frameLength == 0 { break }
            if let c = conv.convert(b) { out.append(c) }
        }
        return out
    }
}
