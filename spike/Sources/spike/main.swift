import AVFoundation
import Foundation
import FoundationModels
import Speech

let usage = """
spike — Phase 0 latency spike for local hold-to-talk dictation

  spike info
      Model availability, Apple FM context size, analyzer format and startup costs.

  spike replay [options] FILE.wav...
      Streams each file into SpeechAnalyzer at real-time pace and measures end-of-audio → final text.
      --per-take        new analyzer for every file (default: one long-lived analyzer)
      --fast            add .fastResults to the transcriber
      --speed X         replay at X× real time (default 1)
      --fm-concurrent   run Apple FM cleanup in a loop while audio streams
      --cleanup         run cleanup on each final transcript
      --manifest PATH   manifest.json with reference text, for WER

  spike live [options]
      Hold the key, talk, release. Needs Microphone + Input Monitoring for your terminal app.
      --key ropt|rcmd|fn            (default ropt = Right Option)
      --audio prepared|cold|warm    (default prepared)
      --takes N                     stop and summarize after N takes (default 10)
      --expect-first WORD           count takes whose first recognized word isn't WORD
      --cleanup --fast

  Common: --json PATH  append one JSON line per take
"""

setvbuf(stdout, nil, _IOLBF, 0)
let debug = ProcessInfo.processInfo.environment["SPIKE_DEBUG"] != nil
var args = Array(CommandLine.arguments.dropFirst())
func flag(_ n: String) -> Bool { if let i = args.firstIndex(of: n) { args.remove(at: i); return true }; return false }
func opt(_ n: String) -> String? {
    guard let i = args.firstIndex(of: n), i + 1 < args.count else { return nil }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}

guard let cmd = args.first else { print(usage); exit(1) }
args.removeFirst()
if let p = opt("--json") {
    FileManager.default.createFile(atPath: p, contents: nil)
    jsonLog = FileHandle(forWritingAtPath: p); jsonLog?.seekToEndOfFile()
}
let locale = Locale(identifier: "en-US")

switch cmd {
case "info":
    print("SpeechTranscriber.isAvailable: \(SpeechTranscriber.isAvailable)")
    print("Installed locales: \(await SpeechTranscriber.installedLocales.map(\.identifier).sorted().joined(separator: ", "))")
    try await StreamingASR.installAssetsIfNeeded(locale: locale)
    for i in 1...2 {
        let t = now()
        let a = try await StreamingASR(locale: locale, fast: false)
        print("Analyzer #\(i): create \(ms(a.timings.create)), prepareToAnalyze \(ms(a.timings.prepare)), start \(ms(a.timings.start)), total \(ms(now() - t)); format \(a.format)")
        await a.shutdown()
    }
    let m = SystemLanguageModel.default
    print("Apple FM availability: \(m.availability)")
    if Cleanup.available {
        print("Apple FM contextSize: \(m.contextSize) tokens")
        let instr = (try? await m.tokenCount(for: cleanupInstructions)) ?? -1
        let probe = (try? await m.tokenCount(for: Replay.fmProbeText)) ?? -1
        let words = normWords(Replay.fmProbeText).count
        print("Tokens: cleanup instructions \(instr), probe text \(probe) for \(words) words (\(String(format: "%.2f", Double(probe) / Double(words))) tokens/word)")
        // ~150 spoken words per minute; output is about the same size as input.
        if probe > 0, instr > 0 {
            let perMin = Double(probe) / Double(words) * 150
            let budget = Double(m.contextSize - instr)
            print(String(format: "  → one request fits about %.1f minutes of speech (input + output both count)", budget / (2 * perMin)))
        }
        var t = now()
        let s = Cleanup.session(); s.prewarm()
        print("prewarm() call returned in \(ms(now() - t))")
        try await Task.sleep(nanoseconds: 1_500_000_000)
        t = now()
        let r = await Cleanup.run(Replay.fmProbeText, session: s)
        print("Cleanup after prewarm: \(ms(r.secs)) → \(r.text ?? r.error ?? "")")
        let r2 = await Cleanup.run(Replay.fmProbeText)
        print("Cleanup, fresh session, no prewarm: \(ms(r2.secs))")
    }

case "replay":
    var r = Replay(files: [])
    r.longLived = !flag("--per-take")
    r.fast = flag("--fast")
    r.fmConcurrent = flag("--fm-concurrent")
    r.cleanup = flag("--cleanup")
    r.speed = Double(opt("--speed") ?? "1") ?? 1
    if let m = opt("--manifest"),
       let arr = try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: m))) as? [[String: Any]] {
        for e in arr { if let id = e["id"] as? String { r.manifest[id] = e } }
    }
    r.files = args
    guard !r.files.isEmpty else { print(usage); exit(1) }
    try await r.run()

case "live":
    guard let key = Live.keys[opt("--key") ?? "ropt"],
          let mode = Live.AudioMode(rawValue: opt("--audio") ?? "prepared") else { print(usage); exit(1) }
    let takes = Int(opt("--takes") ?? "10") ?? 10
    let expect = opt("--expect-first")
    let cleanup = flag("--cleanup"), fast = flag("--fast")
    if !(await AVCaptureDevice.requestAccess(for: .audio)) {
        print("Microphone access denied. Allow your terminal app in System Settings › Privacy & Security › Microphone.")
        exit(1)
    }
    try await StreamingASR.installAssetsIfNeeded(locale: locale)
    let asr = try await StreamingASR(locale: locale, fast: fast)
    // Warm the analyzer with a little silence so take 1 isn't a cold start.
    if let b = AVAudioPCMBuffer(pcmFormat: asr.format, frameCapacity: AVAudioFrameCount(asr.format.sampleRate)) {
        b.frameLength = b.frameCapacity
        asr.feed(b); _ = try await asr.finalizeAll(finish: false)
    }
    let live = Live(key: key, audioMode: mode, cleanup: cleanup, takes: takes, expectFirst: expect, asr: asr)
    live.setUpAudio()
    guard startKeyTap(for: live) else {
        print("Couldn't create the event tap. Allow your terminal app in System Settings › Privacy & Security › Input Monitoring, then rerun.")
        exit(1)
    }
    if cleanup, !Cleanup.available { print("Apple Intelligence model unavailable; --cleanup ignored.") }
    print("Ready. Hold \(key.name), talk, release. Esc cancels. \(takes) takes, then a summary. Ctrl-C quits.")
    signal(SIGINT) { _ in liveRef?.summarize(); exit(0) }
    CFRunLoopRun()

default:
    print(usage); exit(1)
}
