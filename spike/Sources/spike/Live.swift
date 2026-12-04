import AVFoundation
import CoreGraphics
import Foundation
import FoundationModels

/// Hold a key, talk, release: prints the transcript and the latency breakdown for each take.
final class Live: @unchecked Sendable {
    enum AudioMode: String { case cold, prepared, warm }
    struct Key { let code: Int64; let flag: CGEventFlags; let name: String }
    static let keys: [String: Key] = [
        "ropt": Key(code: 61, flag: .maskAlternate, name: "Right Option"),
        "rcmd": Key(code: 54, flag: .maskCommand, name: "Right Command"),
        "fn": Key(code: 63, flag: .maskSecondaryFn, name: "Fn"),
    ]

    let key: Key
    let audioMode: AudioMode
    let cleanup: Bool
    let takesWanted: Int
    let expectFirst: String?
    let asr: StreamingASR
    let q = DispatchQueue(label: "live")   // owns the take state below

    private var engine: AVAudioEngine?
    private var converter: Converter
    // Take state. Written on `q`; the audio thread reads it under `audioLock`.
    private let audioLock = NSLock()
    private var capturing = false
    private var tailTarget: Double?            // key-up time; capture until a buffer ends past it
    private var tailDone: CheckedContinuation<Double, Never>?
    private var firstBufferAt: Double?
    private var firstSampleHost: Double?
    private var preroll: [AVAudioPCMBuffer] = [] // warm mode: last ~0.5 s before key-down
    private var bufferFrames: AVAudioFrameCount = 0

    private var holding = false
    private var tDown = 0.0
    private var tEngineStarted = 0.0
    private var takeStart = 0.0
    private var session: LanguageModelSession?
    private var results: [[String: Double]] = []
    private var clipped = 0

    init(key: Key, audioMode: AudioMode, cleanup: Bool, takes: Int, expectFirst: String?, asr: StreamingASR) {
        self.key = key; self.audioMode = audioMode; self.cleanup = cleanup
        self.takesWanted = takes; self.expectFirst = expectFirst?.lowercased(); self.asr = asr
        self.converter = Converter(to: asr.format)
    }

    // MARK: Audio

    private func makeEngine() -> AVAudioEngine {
        let e = AVAudioEngine()
        let input = e.inputNode
        let fmt = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, when in
            self?.onAudio(buf, when)
        }
        e.prepare()
        return e
    }

    private func onAudio(_ buf: AVAudioPCMBuffer, _ when: AVAudioTime) {
        let t = now()
        let host = AVAudioTime.seconds(forHostTime: when.hostTime)
        let end = host + Double(buf.frameLength) / buf.format.sampleRate
        guard let conv = converter.convert(buf) else { return }
        audioLock.lock()
        bufferFrames = buf.frameLength
        if !capturing {
            if audioMode == .warm {
                preroll.append(conv)
                while preroll.count > 1, preroll.dropFirst().reduce(0.0, { $0 + Double($1.frameLength) }) / asr.format.sampleRate > 0.5 {
                    preroll.removeFirst()
                }
            }
            audioLock.unlock(); return
        }
        if firstBufferAt == nil { firstBufferAt = t; firstSampleHost = host }
        var finished: CheckedContinuation<Double, Never>?
        if let target = tailTarget, end >= target {
            capturing = false; finished = tailDone; tailDone = nil
        }
        audioLock.unlock()
        asr.feed(conv)
        finished?.resume(returning: now())
    }

    func setUpAudio() {
        if audioMode != .cold {
            engine = makeEngine()
            if audioMode == .warm { try? engine?.start() }
        }
        let fmt = AVAudioEngine().inputNode.outputFormat(forBus: 0)
        print("Mic: \(Int(fmt.sampleRate)) Hz, \(fmt.channelCount) ch → analyzer \(Int(asr.format.sampleRate)) Hz")
        switch audioMode {
        case .prepared: print("Audio engine is PREPARED, not running. Check the menu bar now: the orange mic dot should be OFF.")
        case .warm: print("Audio engine is RUNNING all the time (orange dot ON). Key-down feeds the last 0.5 s pre-roll too.")
        case .cold: print("Audio engine is created fresh on every key-down.")
        }
    }

    // MARK: Key events (called on the event-tap run loop)

    func keyDown() {
        let t = now()
        q.async { [self] in
            guard !holding else { return }
            holding = true; tDown = t
            takeStart = asr.position
            if cleanup { session = Cleanup.session(); session?.prewarm() }
            audioLock.lock()
            firstBufferAt = nil; firstSampleHost = nil; tailTarget = nil; capturing = true
            let pre = preroll; preroll = []
            audioLock.unlock()
            for b in pre { asr.feed(b) }
            if audioMode == .cold { engine = makeEngine() }
            if audioMode != .warm {
                do { try engine?.start() } catch { print("engine start failed: \(error)") }
            }
            tEngineStarted = now()
            print("● recording…", terminator: ""); fflush(stdout)
        }
    }

    func cancel() {
        q.async { [self] in
            guard holding else { return }
            holding = false
            audioLock.lock(); capturing = false; tailTarget = nil; audioLock.unlock()
            if audioMode != .warm { stopEngine() }
            print("\r✕ cancelled          ")
        }
    }

    func keyUp() {
        let tUp = now()
        q.async { [self] in
            guard holding else { return }
            holding = false
            let sem = DispatchSemaphore(value: 0)
            Task.detached(priority: .userInitiated) { [self] in
                await finishTake(tUp: tUp)
                sem.signal()
            }
            sem.wait()   // keep takes strictly sequential
        }
    }

    private func snapshot() -> (Double?, Double?, AVAudioFrameCount) {
        audioLock.lock(); defer { audioLock.unlock() }
        return (firstBufferAt, firstSampleHost, bufferFrames)
    }

    private func stopEngine() {
        engine?.stop()
        if audioMode == .prepared { engine?.prepare() } else { engine = nil }
    }

    private func finishTake(tUp: Double) async {
        // Wait for the buffer that covers the key-up moment (or 300 ms at most).
        let tailAt: Double = await withCheckedContinuation { c in
            audioLock.lock()
            if !capturing { audioLock.unlock(); c.resume(returning: now()); return }
            tailTarget = tUp; tailDone = c
            audioLock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { [self] in
                audioLock.lock()
                let pending = tailDone; tailDone = nil; capturing = false
                audioLock.unlock()
                pending?.resume(returning: now())
            }
        }
        if audioMode != .warm { stopEngine() }
        let (fb, fs, bf) = snapshot()

        do {
            let (finRet, ready) = try await asr.finalizeAll(finish: false)
            let raw = await asr.log.text(from: takeStart)
            let audioSecs = asr.position - takeStart
            var row: [String: Double] = [
                "audio_s": audioSecs, "up_to_final_s": ready - tUp, "tail_s": tailAt - tUp,
                "finalize_s": finRet - tailAt, "engine_start_s": tEngineStarted - tDown,
            ]
            if let fb { row["down_to_first_buffer_s"] = fb - tDown }
            if let fs { row["down_to_first_sample_s"] = fs - tDown }
            print("\r", terminator: "")
            var line = String(format: "take %d: %.1f s audio | up→text %.0f ms (tail %.0f, finalize %.0f)",
                              results.count + 1, audioSecs, (ready - tUp) * 1000, (tailAt - tUp) * 1000, (finRet - tailAt) * 1000)
            if let fs { line += String(format: " | down→first sample %.0f ms (engine.start %.0f, buffer %d frames)", (fs - tDown) * 1000, (tEngineStarted - tDown) * 1000, bf) }
            print(line)
            print("  raw:   \(raw.isEmpty ? "(nothing recognized)" : raw)")
            if let expectFirst {
                let first = normWords(raw).first ?? ""
                if first != expectFirst { clipped += 1; print("  ⚠︎ first word was “\(first)”, expected “\(expectFirst)”") }
            }
            if cleanup, let session, !raw.isEmpty {
                let r = await Cleanup.run(raw, session: session)
                row["cleanup_s"] = r.secs
                row["up_to_clean_s"] = now() - tUp
                print(String(format: "  clean (%.0f ms): ", r.secs * 1000) + (r.text ?? "[\(r.error ?? "error")] → raw kept"))
            }
            results.append(row)
            var j: [String: Any] = row; j["mode"] = "live"; j["audio_mode"] = audioMode.rawValue; j["text"] = raw
            emit(j)
            if results.count >= takesWanted { summarize(); exit(0) }
        } catch {
            print("\rfinalize failed: \(error)")
        }
    }

    func summarize() {
        func p(_ k: String) -> String {
            let xs = results.compactMap { $0[k] }
            return xs.isEmpty ? "-" : String(format: "p50 %.0f ms, max %.0f ms", percentile(xs, 0.5) * 1000, xs.max()! * 1000)
        }
        print("\n\(results.count) takes, audio mode \(audioMode.rawValue)")
        print("  key-up → final text:      \(p("up_to_final_s"))")
        print("  key-down → first sample:  \(p("down_to_first_sample_s"))")
        if cleanup { print("  key-up → cleaned text:    \(p("up_to_clean_s"))") }
        if expectFirst != nil { print("  first word clipped: \(clipped) of \(results.count)") }
    }
}

// MARK: - Event tap

nonisolated(unsafe) var liveRef: Live?
nonisolated(unsafe) var tapRef: CFMachPort?

func startKeyTap(for live: Live) -> Bool {
    liveRef = live
    let mask = (CGEventMask(1) << CGEventType.flagsChanged.rawValue) | (CGEventMask(1) << CGEventType.keyDown.rawValue)
    let cb: CGEventTapCallBack = { _, type, event, _ in
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tapRef { CGEvent.tapEnable(tap: t, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard let live = liveRef else { return Unmanaged.passUnretained(event) }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .keyDown, code == 53 { live.cancel() }  // Esc
        if type == .flagsChanged, code == live.key.code {
            if event.flags.contains(live.key.flag) { live.keyDown() } else { live.keyUp() }
        }
        return Unmanaged.passUnretained(event)
    }
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                      eventsOfInterest: mask, callback: cb, userInfo: nil) else { return false }
    tapRef = tap
    let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    return true
}
